# frozen_string_literal: true

require 'fileutils'
require 'uri'
require_relative '../extractors/image'

module PinterestDL
  module TUI
    class DownloadQueue
      PauseSignal = Class.new(StandardError)
      CancelSignal = Class.new(StandardError)
      DEFAULT_WORKERS = 2
      DEFAULT_AUTO_CLEAR_DELAY = 2.5

      Item = Struct.new(
        :id, :pin_id, :title, :url, :filename, :dest_path, :media_type, :quality,
        :status, :bytes_received, :total_bytes, :speed, :eta, :error_message,
        :started_at, :finished_at,
        keyword_init: true
      ) do
        def progress_ratio
          return 1.0 if status == :completed
          return 0.0 unless total_bytes&.positive?

          [[bytes_received.to_f / total_bytes, 0.0].max, 1.0].min
        end

        def percent
          (progress_ratio * 100).round
        end
      end

      def initialize(session:, output_dir: './downloads', on_update: nil, workers: DEFAULT_WORKERS)
        @session = session
        @output_dir = output_dir
        @on_update = on_update
        @items = []
        @next_id = 1
        @completed_total = 0
        @reserved_paths = {}
        @active_attempts = {}
        @attempt_sequence = 0
        @control_flags = {}
        @mutex = Mutex.new
        @work_queue = Queue.new
        @running = true
        @workers = start_workers([workers.to_i, 1].max)
      end

      def items
        @mutex.synchronize { @items.map(&:dup) }
      end

      def active_speed
        @mutex.synchronize do
          @items.select { |i| i.status == :downloading }.sum(&:speed)
        end
      end

      def active_count
        @mutex.synchronize { @items.count { |i| %i[downloading queued].include?(i.status) } }
      end

      def failed_count
        @mutex.synchronize { @items.count { |i| i.status == :failed } }
      end

      def completed_count
        @mutex.synchronize { @completed_total }
      end

      def prune_completed(ttl: DEFAULT_AUTO_CLEAR_DELAY)
        now = monotonic_now
        pruned = @mutex.synchronize do
          before = @items.size
          @items.reject! do |item|
            expired = item.status == :completed && item.finished_at && (now - item.finished_at) >= ttl
            if expired && !@active_attempts.key?(item.id) && @reserved_paths[item.dest_path] == item.id
              @reserved_paths.delete(item.dest_path)
            end
            expired
          end
          before != @items.size
        end
        notify_update if pruned
        pruned
      end

      def enqueue(pin, quality: :originals, video_quality: :best, output_dir: @output_dir)
        url, media_type = resolve_media_url(pin, quality: quality, video_quality: video_quality)
        raise ArgumentError, 'Pin has no downloadable media URL' if url.to_s.strip.empty?

        FileUtils.mkdir_p(output_dir)
        base_filename = build_filename(pin, url, media_type)

        item = @mutex.synchronize do
          filename = unique_filename_unlocked(output_dir, base_filename)
          dest_path = File.join(output_dir, filename)
          created = Item.new(
            id: @next_id,
            pin_id: pin[:id].to_s,
            title: pin[:title].to_s,
            url: url,
            filename: filename,
            dest_path: dest_path,
            media_type: media_type,
            quality: media_type == :video ? video_quality : quality,
            status: :queued,
            bytes_received: 0,
            total_bytes: nil,
            speed: 0.0,
            eta: nil,
            error_message: nil
          )
          @next_id += 1
          @items << created
          @reserved_paths[dest_path] = created.id
          created.dup
        end

        @work_queue << item.id
        notify_update
        item
      end

      def enqueue_batch(pins, quality: :originals, video_quality: :best, output_dir: @output_dir)
        queued = []
        Array(pins).each do |pin|
          queued << enqueue(pin, quality: quality, video_quality: video_quality, output_dir: output_dir)
        rescue ArgumentError
          next
        end
        queued
      end

      def pause(item_id)
        changed = @mutex.synchronize do
          item = find_item_unlocked(item_id)
          return false unless item

          if item.status == :queued
            item.status = :paused
            true
          elsif item.status == :downloading
            token = @active_attempts[item.id]
            @control_flags[token] = :pause if token
            true
          else
            false
          end
        end
        notify_update if changed
        changed
      end

      def resume(item_id)
        requeue = @mutex.synchronize do
          item = find_item_unlocked(item_id)
          return false unless item && %i[paused failed].include?(item.status)

          item.status = :queued
          item.error_message = nil
          true
        end
        if requeue
          @work_queue << item_id
          notify_update
        end
        requeue
      end

      def cancel(item_id)
        changed = @mutex.synchronize do
          item = find_item_unlocked(item_id)
          return false unless item

          if %i[queued paused].include?(item.status)
            item.status = :cancelled
            item.speed = 0.0
            item.eta = nil
            cleanup_part_file(item.dest_path)
            true
          elsif item.status == :downloading
            token = @active_attempts[item.id]
            if token
              @control_flags[token] = :cancel
            else
              item.status = :cancelled
              item.speed = 0.0
              item.eta = nil
              cleanup_attempt_files(item.dest_path)
            end
            true
          else
            false
          end
        end
        notify_update if changed
        changed
      end

      def remove(item_id)
        removed = @mutex.synchronize do
          item = find_item_unlocked(item_id)
          return false unless item

          token = @active_attempts[item.id]
          @control_flags[token] = :cancel if token
          cleanup_part_file(item.dest_path)
          @items.delete(item)
          if !token && @reserved_paths[item.dest_path] == item.id
            @reserved_paths.delete(item.dest_path)
          end
          true
        end
        notify_update if removed
        removed
      end

      def shutdown
        @mutex.synchronize do
          @running = false
          @control_flags.each_key { |k| @control_flags[k] ||= :pause }
        end
        @workers.size.times { @work_queue << nil }
        @workers.each { |w| w.join(2) }
      end

      private

      def start_workers(count)
        Array.new(count) do
          Thread.new do
            Thread.current.report_on_exception = false
            while (item_id = @work_queue.pop)
              break unless running?

              process_item(item_id)
            end
          end
        end
      end

      def running?
        @mutex.synchronize { @running }
      end

      def process_item(item_id)
        snapshot = nil
        token = nil
        @mutex.synchronize do
          item = find_item_unlocked(item_id)
          next unless item&.status == :queued

          item.status = :downloading
          item.started_at = monotonic_now
          item.error_message = nil
          @attempt_sequence += 1
          token = @attempt_sequence
          @active_attempts[item.id] = token
          @control_flags[token] = nil
          snapshot = item.dup
        end
        return unless snapshot

        notify_update
        execute_real_download(snapshot, token)
      end

      def execute_real_download(snapshot, token)
        @session.download(
          snapshot.url,
          path: snapshot.dest_path,
          overwrite: true,
          resume: true
        ) do |progress|
          check_control_signal!(snapshot.id, token)
          update_item_progress(snapshot.id, progress, token)
        end

        complete_attempt(snapshot, token)
      rescue PauseSignal
        pause_attempt(snapshot, token)
      rescue CancelSignal
        cancel_attempt(snapshot, token)
      rescue PinterestDL::Error, StandardError => e
        fail_attempt(snapshot, token, e)
      ensure
        finish_attempt(snapshot, token)
      end

      def check_control_signal!(item_id, token)
        flag = @mutex.synchronize do
          current = @control_flags[token]
          item = find_item_unlocked(item_id)
          current = :cancel if current.nil? && (@active_attempts[item_id] != token || item.nil?)
          current
        end
        raise PauseSignal if flag == :pause
        raise CancelSignal if flag == :cancel
      end

      def update_item_progress(item_id, progress, token)
        received = progress.is_a?(Hash) ? progress[:received].to_i : progress.to_i
        total = progress.is_a?(Hash) ? progress[:total] : nil
        speed = progress.is_a?(Hash) ? progress[:speed].to_f : 0.0
        remaining = total&.positive? ? [total - received, 0].max : nil
        eta = remaining && speed.positive? ? (remaining.to_f / speed) : nil

        @mutex.synchronize do
          item = find_item_unlocked(item_id)
          next unless item && @active_attempts[item_id] == token

          item.bytes_received = received
          item.total_bytes = total if total&.positive?
          item.speed = speed
          item.eta = eta
        end
        notify_update
      end

      def complete_attempt(snapshot, token)
        outcome = @mutex.synchronize do
          item = find_item_unlocked(snapshot.id)
          current = @active_attempts[snapshot.id] == token
          if current && item && @control_flags[token] != :cancel
            final_size = File.exist?(snapshot.dest_path) ? File.size(snapshot.dest_path) : nil
            item.status = :completed
            item.bytes_received = final_size if final_size
            item.total_bytes = final_size if final_size
            item.speed = 0.0
            item.eta = 0.0
            item.finished_at = monotonic_now
            @completed_total += 1
            release_attempt_locked(snapshot.id, token)
            :completed
          else
            if current && item
              item.status = :cancelled
              item.speed = 0.0
              item.eta = nil
            end
            if current
              cleanup_attempt_files(snapshot.dest_path)
              release_attempt_locked(snapshot.id, token)
              :cancelled
            else
              :ignored
            end
          end
        end
        notify_update unless outcome == :ignored
      end

      def pause_attempt(snapshot, token)
        outcome = @mutex.synchronize do
          next :ignored unless @active_attempts[snapshot.id] == token

          item = find_item_unlocked(snapshot.id)
          if item.nil? || @control_flags[token] == :cancel
            if item
              item.status = :cancelled
              item.speed = 0.0
              item.eta = nil
            end
            cleanup_attempt_files(snapshot.dest_path)
            release_attempt_locked(snapshot.id, token)
            :cancelled
          else
            item.status = :paused
            item.speed = 0.0
            item.eta = nil
            release_attempt_locked(snapshot.id, token)
            :paused
          end
        end
        notify_update unless outcome == :ignored
      end

      def cancel_attempt(snapshot, token)
        changed = @mutex.synchronize do
          next false unless @active_attempts[snapshot.id] == token

          item = find_item_unlocked(snapshot.id)
          if item
            item.status = :cancelled
            item.speed = 0.0
            item.eta = nil
          end
          cleanup_attempt_files(snapshot.dest_path)
          release_attempt_locked(snapshot.id, token)
          true
        end
        notify_update if changed
      end

      def fail_attempt(snapshot, token, error)
        outcome = @mutex.synchronize do
          next :ignored unless @active_attempts[snapshot.id] == token

          item = find_item_unlocked(snapshot.id)
          flag = @control_flags[token]
          if item.nil? || flag == :cancel
            if item
              item.status = :cancelled
              item.speed = 0.0
              item.eta = nil
            end
            cleanup_attempt_files(snapshot.dest_path)
            release_attempt_locked(snapshot.id, token)
            :cancelled
          elsif flag == :pause
            item.status = :paused
            item.speed = 0.0
            item.eta = nil
            release_attempt_locked(snapshot.id, token)
            :paused
          else
            item.status = :failed
            item.speed = 0.0
            item.eta = nil
            item.error_message = error.message.to_s
            release_attempt_locked(snapshot.id, token)
            :failed
          end
        end
        notify_update unless outcome == :ignored
      end

      def release_attempt_locked(item_id, token)
        @control_flags.delete(token)
        @active_attempts.delete(item_id) if @active_attempts[item_id] == token
      end

      def finish_attempt(snapshot, token)
        @mutex.synchronize do
          @control_flags.delete(token)
          @active_attempts.delete(snapshot.id) if @active_attempts[snapshot.id] == token
          still_listed = @items.any? { |item| item.id == snapshot.id }
          if !still_listed && @reserved_paths[snapshot.dest_path] == snapshot.id
            @reserved_paths.delete(snapshot.dest_path)
          end
        end
      end

      def resolve_media_url(pin, quality:, video_quality:)
        if !pin[:video_url].to_s.empty?
          url = apply_video_quality(pin[:video_url], video_quality)
          [url, :video]
        else
          raw = pin[:image_url].to_s
          url = raw.empty? ? '' : Extractors::Image.apply_quality(raw, quality)
          [url, :image]
        end
      end

      def apply_video_quality(url, video_quality)
        return url if video_quality == :best || video_quality.nil?

        str = url.to_s
        case video_quality.to_sym
        when :'720p' then str.sub(%r{/(?:1080p|480p|360p)/}, '/720p/')
        when :'480p' then str.sub(%r{/(?:1080p|720p|360p)/}, '/480p/')
        when :'1080p' then str.sub(%r{/(?:720p|480p|360p)/}, '/1080p/')
        else str
        end
      end

      def unique_filename_unlocked(output_dir, filename)
        extension = File.extname(filename)
        stem = File.basename(filename, extension)
        counter = 2
        candidate = filename
        loop do
          path = File.join(output_dir, candidate)
          taken = @reserved_paths.key?(path) ||
                  @items.any? { |item| item.dest_path == path } ||
                  (File.exist?(path) && File.size(path).positive?) ||
                  part_file_present?(path)
          return candidate unless taken

          candidate = "#{stem}_#{counter}#{extension}"
          counter += 1
        end
      end

      def part_file_present?(path)
        directory = File.dirname(path)
        base = File.basename(path)
        Dir.children(directory).any? do |entry|
          entry == "#{base}.part" || entry.start_with?("#{base}.part.")
        end
      rescue SystemCallError
        false
      end

      def build_filename(pin, url, media_type)
        default_ext = media_type == :video ? '.mp4' : '.jpg'
        ext = begin
          found = File.extname(URI.parse(url).path.to_s)
          found.match?(/\A\.[A-Za-z0-9]{2,5}\z/) ? found : default_ext
        rescue URI::InvalidURIError
          default_ext
        end
        raw_title = pin[:title].to_s.strip.downcase.gsub(/[^a-z0-9]+/, '_').gsub(/\A_|_\z/, '')
        pin_id = pin[:id].to_s.gsub(/[^A-Za-z0-9_-]/, '')
        stem = if !raw_title.empty?
                 raw_title[0, 24]
               elsif !pin_id.empty?
                 "pin_#{pin_id}"
               else
                 "pin_#{Time.now.to_i}"
               end
        suffix = pin_id.empty? ? '' : "_#{pin_id[-6, 6] || pin_id}"
        "#{stem}#{suffix}#{ext}"
      end

      def cleanup_part_file(dest_path)
        part = "#{dest_path}.part"
        FileUtils.rm_f(part) if File.exist?(part)
      end

      def cleanup_attempt_files(dest_path)
        cleanup_part_file(dest_path)
        FileUtils.rm_f(dest_path) if File.exist?(dest_path)
      end

      def find_item_unlocked(item_id)
        @items.find { |i| i.id == item_id }
      end

      def notify_update
        @on_update&.call
      end

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end

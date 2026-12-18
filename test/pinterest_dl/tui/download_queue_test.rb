# frozen_string_literal: true

require_relative '../../test_helper'
require 'tmpdir'
require 'pinterest_dl/tui'

class TUIDownloadQueueTest < Minitest::Test
  class StubSession
    attr_reader :downloads

    def initialize(behavior: nil)
      @behavior = behavior
      @downloads = []
    end

    def config
      @config ||= PinterestDL::Configuration.new
    end

    def download(url, path:, **options, &progress)
      @downloads << { url: url, path: path, options: options }
      if @behavior
        @behavior.call(url, path, progress)
      else
        progress&.call({ received: 50, total: 100, speed: 50.0, url: url })
        File.binwrite(path, 'DATA' * 25)
        progress&.call({ received: 100, total: 100, speed: 100.0, url: url })
      end
      path
    end
  end

  def wait_until(timeout: 2.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield
      raise 'Timed out waiting for queue state' if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep(0.01)
    end
  end

  def test_enqueues_and_completes_real_session_download
    Dir.mktmpdir do |dir|
      session = StubSession.new
      queue = PinterestDL::TUI::DownloadQueue.new(session: session, output_dir: dir)
      pin = { id: '101', title: 'Sakura Night', image_url: 'https://i.pinimg.com/736x/aa/bb/neon.jpg', video_url: nil }

      item = queue.enqueue(pin, quality: :originals)
      wait_until { queue.completed_count == 1 }

      finished = queue.items.find { |i| i.id == item.id }
      assert_equal :completed, finished.status
      assert_equal 'sakura_night_101.jpg', finished.filename
      assert_equal 100, finished.percent
      assert_equal 'https://i.pinimg.com/originals/aa/bb/neon.jpg', session.downloads.first[:url]
      assert File.exist?(finished.dest_path)
    ensure
      queue&.shutdown
    end
  end

  def test_records_errors_and_retries_on_resume
    Dir.mktmpdir do |dir|
      attempts = 0
      session = StubSession.new(behavior: lambda do |_url, path, _progress|
        attempts += 1
        raise PinterestDL::NetworkError, 'connection reset' if attempts == 1

        File.binwrite(path, 'RECOVERED')
      end)

      queue = PinterestDL::TUI::DownloadQueue.new(session: session, output_dir: dir)
      pin = { id: '202', title: 'Neon City', image_url: nil, video_url: 'https://v1.pinimg.com/videos/mc/720p/clip.mp4' }

      item = queue.enqueue(pin, video_quality: :'480p')
      wait_until { queue.failed_count == 1 }

      assert_equal :failed, queue.items.first.status
      assert_includes queue.items.first.error_message, 'connection reset'
      assert_equal 'https://v1.pinimg.com/videos/mc/480p/clip.mp4', session.downloads.first[:url]

      assert queue.resume(item.id)
      wait_until { queue.completed_count == 1 }
      assert_equal :completed, queue.items.first.status
    ensure
      queue&.shutdown
    end
  end

  def test_remove_cancels_active_transfer_and_cleans_part_file
    Dir.mktmpdir do |dir|
      gate = Queue.new
      started = Queue.new
      session = StubSession.new(behavior: lambda do |_url, path, progress|
        File.binwrite("#{path}.part", 'PARTIAL')
        started << true
        gate.pop
        progress&.call({ received: 7, total: 100, speed: 10.0 })
      end)

      queue = PinterestDL::TUI::DownloadQueue.new(session: session, output_dir: dir)
      pin = { id: '303', title: 'Slow Pin', image_url: 'https://i.pinimg.com/originals/slow.jpg', video_url: nil }

      item = queue.enqueue(pin)
      started.pop
      assert queue.remove(item.id)
      gate << true

      assert_empty queue.items
      refute File.exist?("#{item.dest_path}.part")
    ensure
      queue&.shutdown
    end
  end

  def test_remove_keeps_cancel_signal_active_for_running_worker
    Dir.mktmpdir do |dir|
      gate = Queue.new
      started = Queue.new
      session = StubSession.new(behavior: lambda do |_url, path, progress|
        File.binwrite("#{path}.part", 'PARTIAL')
        started << true
        gate.pop
        progress&.call({ received: 7, total: 100, speed: 10.0 })
        File.binwrite(path, 'SHOULD_NOT_BE_WRITTEN')
      end)

      queue = PinterestDL::TUI::DownloadQueue.new(session: session, output_dir: dir)
      pin = { id: '304', title: 'Slow Pin', image_url: 'https://i.pinimg.com/originals/slow.jpg', video_url: nil }

      item = queue.enqueue(pin)
      started.pop
      assert queue.remove(item.id)
      gate << true
      queue.shutdown

      refute File.exist?(item.dest_path)
    ensure
      queue&.shutdown
    end
  end

  def test_enqueue_assigns_unique_destinations_for_colliding_filenames
    Dir.mktmpdir do |dir|
      session = StubSession.new(behavior: lambda do |url, path, progress|
        File.binwrite(path, url)
        progress&.call({ received: 1, total: 1, speed: 1.0 })
        path
      end)
      queue = PinterestDL::TUI::DownloadQueue.new(session: session, output_dir: dir)
      pin_a = { id: '1000001', title: 'Same Title', image_url: 'https://i.pinimg.com/originals/a.jpg', video_url: nil }
      pin_b = { id: '2000001', title: 'Same Title', image_url: 'https://i.pinimg.com/originals/b.jpg', video_url: nil }

      item_a = queue.enqueue(pin_a)
      item_b = queue.enqueue(pin_b)
      refute_equal item_a.dest_path, item_b.dest_path

      wait_until { queue.completed_count == 2 }
      assert_equal pin_a[:image_url], File.binread(item_a.dest_path)
      assert_equal pin_b[:image_url], File.binread(item_b.dest_path)
    ensure
      queue&.shutdown
    end
  end

  def test_enqueue_avoids_leftover_part_and_suffixed_part_files
    Dir.mktmpdir do |dir|
      File.binwrite(File.join(dir, 'leftover_part_505.jpg.part.123.456.1'), 'STALE')
      File.binwrite(File.join(dir, 'leftover_part_505_2.jpg.part'), 'STALE')
      session = StubSession.new
      queue = PinterestDL::TUI::DownloadQueue.new(session: session, output_dir: dir)
      pin = { id: '505', title: 'Leftover Part', image_url: 'https://i.pinimg.com/originals/left.jpg', video_url: nil }

      item = queue.enqueue(pin)

      assert_equal 'leftover_part_505_3.jpg', item.filename
      wait_until { queue.completed_count == 1 }
      assert File.exist?(item.dest_path)
    ensure
      queue&.shutdown
    end
  end

  def test_cancel_after_last_progress_cleans_late_published_file
    Dir.mktmpdir do |dir|
      started = Queue.new
      gate = Queue.new
      session = StubSession.new(behavior: lambda do |_url, path, progress|
        File.binwrite("#{path}.part", 'PARTIAL')
        progress&.call({ received: 50, total: 100, speed: 50.0 })
        started << true
        gate.pop
        File.binwrite(path, 'LATE_CANCEL_CONTENT')
      end)
      queue = PinterestDL::TUI::DownloadQueue.new(session: session, output_dir: dir)
      pin = { id: '404', title: 'Late Cancel', image_url: 'https://i.pinimg.com/originals/cancel.jpg', video_url: nil }

      item = queue.enqueue(pin)
      started.pop
      assert queue.cancel(item.id)
      gate << true
      wait_until { queue.items.first&.status == :cancelled }

      assert_equal :cancelled, queue.items.first.status
      refute File.exist?(item.dest_path)
      refute File.exist?("#{item.dest_path}.part")
    ensure
      gate << true
      queue&.shutdown
    end
  end

  def test_remove_active_download_keeps_reservation_until_worker_settles
    Dir.mktmpdir do |dir|
      started = Queue.new
      gate = Queue.new
      attempts = 0
      session = StubSession.new(behavior: lambda do |_url, path, progress|
        attempts += 1
        if attempts == 1
          File.binwrite("#{path}.part", 'PARTIAL')
          started << true
          gate.pop
          File.binwrite(path, 'LATE_REMOVED_CONTENT')
        else
          File.binwrite(path, 'FRESH_CONTENT')
          progress&.call({ received: 13, total: 13, speed: 13.0 })
        end
      end)
      queue = PinterestDL::TUI::DownloadQueue.new(session: session, output_dir: dir, workers: 1)
      pin = { id: '305', title: 'Slow Pin', image_url: 'https://i.pinimg.com/originals/slow.jpg', video_url: nil }

      item = queue.enqueue(pin)
      started.pop
      assert queue.remove(item.id)
      replacement = queue.enqueue(pin)

      refute_equal item.dest_path, replacement.dest_path
      assert_equal 'slow_pin_305_2.jpg', replacement.filename
      refute File.exist?(item.dest_path)

      gate << true
      wait_until { queue.completed_count == 1 }

      finished = queue.items.find { |i| i.id == replacement.id }
      assert_equal :completed, finished.status
      assert_equal 'FRESH_CONTENT', File.binread(replacement.dest_path)
      refute File.exist?(item.dest_path)
    ensure
      gate << true
      queue&.shutdown
    end
  end

  def test_resume_during_failure_keeps_pause_signal_for_new_attempt
    Dir.mktmpdir do |dir|
      regular_url = 'https://i.pinimg.com/originals/retry_pause.jpg'
      sentinel_url = 'https://i.pinimg.com/originals/sentinel.jpg'
      attempts = Hash.new(0)
      release_second = Queue.new
      paused_for_old = Queue.new
      paused_for_main = Queue.new
      sentinel_started = Queue.new
      session = StubSession.new(behavior: lambda do |url, path, progress|
        if url == regular_url
          attempts[url] += 1
          if attempts[url] == 1
            raise PinterestDL::NetworkError, 'transient failure'
          end

          release_second.pop
          File.binwrite("#{path}.part", 'PARTIAL')
          progress&.call({ received: 100, total: 100, speed: 100.0 })
          File.binwrite(path, 'REGULAR_SHOULD_NOT_COMPLETE')
        else
          sentinel_started << true
          File.binwrite(path, 'SENTINEL')
          progress&.call({ received: 8, total: 8, speed: 8.0 })
        end
      end)
      queue = nil
      resumed = false
      pause_requested = false
      handler = lambda do
        next unless queue

        regular = queue.items.find { |i| i.url == regular_url }
        next unless regular

        if regular.status == :failed && !resumed
          resumed = true
          queue.resume(regular.id)
          paused_for_old.pop
        elsif regular.status == :downloading && resumed && !pause_requested
          pause_requested = true
          queue.pause(regular.id)
          paused_for_old << true
          paused_for_main << true
        end
      end
      queue = PinterestDL::TUI::DownloadQueue.new(
        session: session,
        output_dir: dir,
        workers: 2,
        on_update: handler
      )
      regular_pin = { id: '401', title: 'Retry Pause', image_url: regular_url, video_url: nil }
      sentinel_pin = { id: '402', title: 'Sentinel', image_url: sentinel_url, video_url: nil }

      regular = queue.enqueue(regular_pin)
      paused_for_main.pop
      queue.enqueue(sentinel_pin)
      sentinel_started.pop
      release_second << true
      wait_until do
        state = queue.items.find { |i| i.id == regular.id }
        state && %i[paused completed failed].include?(state.status)
      end

      finished = queue.items.find { |i| i.id == regular.id }
      assert_equal :paused, finished.status
      assert File.exist?("#{finished.dest_path}.part")
      refute File.exist?(regular.dest_path)
    ensure
      paused_for_old << true
      release_second << true
      queue&.shutdown
    end
  end
end

# frozen_string_literal: true

require_relative '../test_helper'
require 'tmpdir'
require 'socket'

class DownloaderTest < Minitest::Test
  def drain_headers(sock)
    loop do
      line = sock.gets
      break if line.nil? || line == "\r\n"
    end
  end

  JPEG_DATA = "\xFF\xD8\xFF\xE0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00payload".b.freeze

  def test_download_writes_body_to_path
    Dir.mktmpdir do |dir|
      client = FakeClient.new({ /pinimg/ => JPEG_DATA })
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new)

      path = File.join(dir, 'img.jpg')
      downloader.download('https://i.pinimg.com/originals/a.jpg', path: path)

      assert File.exist?(path)
      assert_equal JPEG_DATA, File.binread(path)
    end
  end

  def test_download_batch_reports_successes_and_failures
    Dir.mktmpdir do |dir|
      client = FakeClient.new(
        {
          'https://i.pinimg.com/originals/good.jpg' => JPEG_DATA,
          'https://i.pinimg.com/originals/bad.jpg' => proc { raise 'boom' }
        }
      )
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new)

      progress_calls = []
      result = downloader.download_batch(
        ['https://i.pinimg.com/originals/good.jpg', 'https://i.pinimg.com/originals/bad.jpg'],
        dir: dir
      ) { |done, total, _url| progress_calls << [done, total] }

      assert_kind_of PinterestDL::DownloadReport, result
      assert_equal 1, result[:succeeded].size
      assert_equal 1, result[:failed].size
      assert_equal [[1, 2], [2, 2]], progress_calls
    end
  end

  def test_download_rejects_empty_url_or_path
    downloader = PinterestDL::Downloader.new(client: FakeClient.new, config: PinterestDL::Configuration.new)
    assert_raises(ArgumentError) { downloader.download('', path: 'out.jpg') }
    assert_raises(ArgumentError) { downloader.download('https://i.pinimg.com/originals/a.jpg', path: '  ') }
  end

  def test_download_batch_supports_custom_filename_callable
    Dir.mktmpdir do |dir|
      client = FakeClient.new({ /pinimg/ => JPEG_DATA })
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new)
      res = downloader.download_batch(
        ['https://i.pinimg.com/originals/a.jpg'],
        dir: dir,
        filename: ->(_u, i) { "custom_#{i}.jpg" }
      )
      assert_equal [File.join(dir, 'custom_0.jpg')], res[:succeeded]
    end
  end

  def test_1_resumes_partial_download_when_server_returns_valid_206_content_range
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    full_payload = JPEG_DATA + ('A' * 100).b
    total_len = full_payload.bytesize
    rest = full_payload.byteslice(10..-1)
    seen_range = nil

    thread = Thread.new do
      sock = server.accept
      _req = sock.gets
      while (line = sock.gets) && line != "\r\n"
        seen_range = line.strip if line.downcase.start_with?('range:')
      end
      headers = [
        'HTTP/1.1 206 Partial Content',
        'Content-Type: image/jpeg',
        "Content-Range: bytes 10-#{total_len - 1}/#{total_len}",
        "Content-Length: #{rest.bytesize}",
        'Connection: close'
      ].join("\r\n")
      sock.write "#{headers}\r\n\r\n#{rest}"
      sock.close
    end

    Dir.mktmpdir do |dir|
      config = PinterestDL::Configuration.new(allow_local_network: true, resume: true)
      client = PinterestDL::Client.new(config: config)
      downloader = PinterestDL::Downloader.new(client: client, config: config)

      path = File.join(dir, 'resumed.jpg')
      File.binwrite("#{path}.part", full_payload.byteslice(0, 10))

      downloader.download("http://127.0.0.1:#{port}/img.jpg", path: path, resume: true)
      assert_equal 'Range: bytes=10-', seen_range
      assert_equal full_payload, File.binread(path)
      refute File.exist?("#{path}.part")
    end
  ensure
    thread&.kill
    server&.close
  end

  def test_2_rejects_206_response_missing_content_range
    Dir.mktmpdir do |dir|
      full_payload = JPEG_DATA + ('B' * 50).b
      rest = full_payload.byteslice(10..-1)
      client = FakeClient.new(
        { /pinimg/ => rest },
        raw_headers: {
          /pinimg/ => {
            'status' => '206',
            'content-type' => 'image/jpeg',
            'content-length' => rest.bytesize.to_s
          }
        }
      )
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new(resume: true))

      path = File.join(dir, 'missing_cr.jpg')
      File.binwrite("#{path}.part", full_payload.byteslice(0, 10))

      assert_raises(PinterestDL::InvalidResponseError) do
        downloader.download('https://i.pinimg.com/originals/missing_cr.jpg', path: path, resume: true)
      end
      refute File.exist?(path)
    end
  end

  def test_3_rejects_206_response_with_wrong_start_offset
    Dir.mktmpdir do |dir|
      full_payload = JPEG_DATA + ('C' * 50).b
      total_len = full_payload.bytesize
      wrong_slice = full_payload.byteslice(20..-1)
      client = FakeClient.new(
        { /pinimg/ => wrong_slice },
        raw_headers: {
          /pinimg/ => {
            'status' => '206',
            'content-type' => 'image/jpeg',
            'content-range' => "bytes 20-#{total_len - 1}/#{total_len}",
            'content-length' => wrong_slice.bytesize.to_s
          }
        }
      )
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new(resume: true))

      path = File.join(dir, 'wrong_offset.jpg')
      File.binwrite("#{path}.part", full_payload.byteslice(0, 10))

      assert_raises(PinterestDL::InvalidResponseError) do
        downloader.download('https://i.pinimg.com/originals/wrong_offset.jpg', path: path, resume: true)
      end
      refute File.exist?(path)
    end
  end

  def test_4_rejects_206_response_with_inconsistent_range_length
    Dir.mktmpdir do |dir|
      full_payload = JPEG_DATA + ('D' * 50).b
      total_len = full_payload.bytesize
      short_body = full_payload.byteslice(10, 15)
      client = FakeClient.new(
        { /pinimg/ => short_body },
        raw_headers: {
          /pinimg/ => {
            'status' => '206',
            'content-type' => 'image/jpeg',
            'content-range' => "bytes 10-#{total_len - 1}/#{total_len}"
          }
        }
      )
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new(resume: true))

      path = File.join(dir, 'bad_range_len.jpg')
      File.binwrite("#{path}.part", full_payload.byteslice(0, 10))

      assert_raises(PinterestDL::IncompleteDownloadError) do
        downloader.download('https://i.pinimg.com/originals/bad_range_len.jpg', path: path, resume: true)
      end
      refute File.exist?(path)
    end
  end

  def test_5_restarts_from_beginning_when_server_returns_200_after_range_request
    Dir.mktmpdir do |dir|
      client = FakeClient.new(
        { /pinimg/ => JPEG_DATA },
        raw_headers: {
          /pinimg/ => {
            'status' => '200',
            'content-type' => 'image/jpeg',
            'content-length' => JPEG_DATA.bytesize.to_s
          }
        }
      )
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new(resume: true))

      path = File.join(dir, 'fallback200.jpg')
      File.binwrite("#{path}.part", 'STALE_BYTES_THAT_MUST_NOT_REMAIN'.b)

      downloader.download('https://i.pinimg.com/originals/fallback200.jpg', path: path, resume: true)
      assert_equal 'bytes=32-', client.last_headers['Range']
      assert_equal JPEG_DATA, File.binread(path)
    end
  end

  def test_6_finalizes_download_on_416_when_part_file_is_already_complete
    Dir.mktmpdir do |dir|
      client = FakeClient.new(
        { /pinimg/ => '' },
        raw_headers: {
          /pinimg/ => {
            'status' => '416',
            'content-range' => "bytes */#{JPEG_DATA.bytesize}"
          }
        }
      )
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new(resume: true))

      path = File.join(dir, 'already_done.jpg')
      File.binwrite("#{path}.part", JPEG_DATA)

      downloader.download('https://i.pinimg.com/originals/already_done.jpg', path: path, resume: true)
      assert_equal 1, client.calls.size
      assert File.exist?(path)
      assert_equal JPEG_DATA, File.binread(path)
      refute File.exist?("#{path}.part")
    end
  end

  def test_7_restarts_from_scratch_on_416_when_part_file_is_incomplete
    Dir.mktmpdir do |dir|
      client = FakeClient.new(
        { /pinimg/ => ['', JPEG_DATA] },
        raw_headers: {
          /pinimg/ => [
            { 'status' => '416', 'content-range' => "bytes */#{JPEG_DATA.bytesize}" },
            { 'status' => '200', 'content-type' => 'image/jpeg', 'content-length' => JPEG_DATA.bytesize.to_s }
          ]
        }
      )
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new(resume: true))

      path = File.join(dir, 'incomplete_416.jpg')
      File.binwrite("#{path}.part", JPEG_DATA.byteslice(0, 8))

      downloader.download('https://i.pinimg.com/originals/incomplete_416.jpg', path: path, resume: true)
      assert_equal 2, client.calls.size
      assert_equal 'bytes=8-', client.request_headers_history[0]['Range']
      assert_nil client.request_headers_history[1]['Range']
      assert_equal JPEG_DATA, File.binread(path)
    end
  end

  def test_8_resumes_via_direct_to_part_preserving_previous_part_content
    Dir.mktmpdir do |dir|
      full_payload = JPEG_DATA + ('Z' * 40).b
      total_len = full_payload.bytesize
      rest = full_payload.byteslice(12..-1)
      client = FakeClient.new(
        { /pinimg/ => rest },
        raw_headers: {
          /pinimg/ => {
            'status' => '206',
            'content-type' => 'image/jpeg',
            'content-range' => "bytes 12-#{total_len - 1}/#{total_len}",
            'content-length' => rest.bytesize.to_s
          }
        }
      )
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new(resume: true))

      path = File.join(dir, 'direct_resume.jpg')
      File.binwrite("#{path}.part", full_payload.byteslice(0, 12))

      downloader.download('https://i.pinimg.com/originals/direct_resume.jpg', path: path, resume: true)
      assert_equal 'bytes=12-', client.last_headers['Range']
      assert_equal full_payload, File.binread(path)
    end
  end

  def test_9_enforces_max_size_on_combined_final_size_during_resume
    Dir.mktmpdir do |dir|
      full_payload = JPEG_DATA + ('M' * 80).b
      total_len = full_payload.bytesize
      rest = full_payload.byteslice(60..-1)
      client = FakeClient.new(
        { /pinimg/ => rest },
        raw_headers: {
          /pinimg/ => {
            'status' => '206',
            'content-type' => 'image/jpeg',
            'content-range' => "bytes 60-#{total_len - 1}/#{total_len}",
            'content-length' => rest.bytesize.to_s
          }
        }
      )
      config = PinterestDL::Configuration.new(resume: true, max_file_size: 90)
      downloader = PinterestDL::Downloader.new(client: client, config: config)

      path = File.join(dir, 'max_resume.jpg')
      File.binwrite("#{path}.part", full_payload.byteslice(0, 60))

      err = assert_raises(PinterestDL::FileTooLargeError) do
        downloader.download('https://i.pinimg.com/originals/max_resume.jpg', path: path, resume: true)
      end
      assert_equal 90, err.max_size
      assert_equal total_len, err.actual_size
      refute File.exist?(path)
      refute File.exist?("#{path}.part")
    end
  end

  def test_10_executes_progress_callback_outside_internal_mutex
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    thread = Thread.new do
      loop do
        sock = server.accept
        drain_headers(sock)
        sock.write "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: #{JPEG_DATA.bytesize}\r\nConnection: close\r\n\r\n#{JPEG_DATA}"
        sock.close
      rescue StandardError
        break
      end
    end

    Dir.mktmpdir do |dir|
      config = PinterestDL::Configuration.new(allow_local_network: true, concurrency: 2)
      client = PinterestDL::Client.new(config: config)
      downloader = PinterestDL::Downloader.new(client: client, config: config)

      barrier = Queue.new
      entered = Queue.new
      callback_calls = 0
      cb_mutex = Mutex.new

      urls = ["http://127.0.0.1:#{port}/1.jpg", "http://127.0.0.1:#{port}/2.jpg"]
      report = downloader.download_batch(urls, dir: dir, concurrency: 2) do |done, _total, _url|
        cb_mutex.synchronize { callback_calls += 1 }
        if done == 1
          entered << true
          Timeout.timeout(2) { barrier.pop }
        else
          entered.pop
          barrier << true
        end
      end

      assert_equal 2, report.succeeded.size
      assert_equal 2, callback_calls
    end
  ensure
    thread&.kill
    server&.close
  end

  def test_11_callback_exception_does_not_corrupt_workers_or_batch_results
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    thread = Thread.new do
      loop do
        sock = server.accept
        drain_headers(sock)
        sock.write "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: #{JPEG_DATA.bytesize}\r\nConnection: close\r\n\r\n#{JPEG_DATA}"
        sock.close
      rescue StandardError
        break
      end
    end

    Dir.mktmpdir do |dir|
      config = PinterestDL::Configuration.new(allow_local_network: true, concurrency: 2)
      config.logger.level = Logger::FATAL
      client = PinterestDL::Client.new(config: config)
      downloader = PinterestDL::Downloader.new(client: client, config: config)

      urls = Array.new(4) { |i| "http://127.0.0.1:#{port}/item_#{i}.jpg" }
      report = downloader.download_batch(urls, dir: dir, concurrency: 2) do |_done, _total, _url|
        raise StandardError, 'progress UI crashed'
      end

      assert_equal 4, report.succeeded.size
      assert_empty report.failed
    end
  ensure
    thread&.kill
    server&.close
  end

  def test_12_concurrent_workers_avoid_race_conditions_and_rename_colliding_files
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    thread = Thread.new do
      loop do
        sock = server.accept
        drain_headers(sock)
        sock.write "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: #{JPEG_DATA.bytesize}\r\nConnection: close\r\n\r\n#{JPEG_DATA}"
        sock.close
      rescue StandardError
        break
      end
    end

    Dir.mktmpdir do |dir|
      config = PinterestDL::Configuration.new(allow_local_network: true, concurrency: 4, deduplicate: false, collision_strategy: :rename)
      client = PinterestDL::Client.new(config: config)
      downloader = PinterestDL::Downloader.new(client: client, config: config)

      urls = Array.new(8) { |i| "http://127.0.0.1:#{port}/img_#{i}.jpg" }
      report = downloader.download_batch(
        urls,
        dir: dir,
        concurrency: 4,
        collision_strategy: :rename,
        filename: ->(_u, _i) { 'same_name.jpg' }
      )

      assert_equal 8, report.succeeded.size
      assert_equal 8, report.succeeded.uniq.size
      assert(report.succeeded.all? { |f| File.exist?(f) })
    end
  ensure
    thread&.kill
    server&.close
  end

  def test_13_does_not_deduplicate_urls_with_distinct_meaningful_query_strings
    Dir.mktmpdir do |dir|
      client = FakeClient.new({ /pinimg/ => JPEG_DATA })
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new)

      urls = [
        'https://i.pinimg.com/originals/media.jpg?id=101&variant=a',
        'https://i.pinimg.com/originals/media.jpg?id=102&variant=b'
      ]
      report = downloader.download_batch(urls, dir: dir, deduplicate: true)

      assert_equal 2, report.succeeded.size
      assert_empty report.duplicates
    end
  end

  def test_14_deduplicates_genuinely_identical_urls_and_strips_only_tracking_params
    Dir.mktmpdir do |dir|
      client = FakeClient.new({ /pinimg/ => JPEG_DATA })
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new)

      urls = [
        'https://i.pinimg.com/originals/dup.jpg?id=5&utm_source=share',
        'https://I.PINIMG.COM:443/originals/dup.jpg?utm_medium=social&id=5#section',
        'https://i.pinimg.com/originals/unique.jpg'
      ]
      report = downloader.download_batch(urls, dir: dir, deduplicate: true)

      assert_equal 2, report.succeeded.size
      assert_equal 1, report.duplicates.size
    end
  end

  def test_15_rejects_invalid_collision_strategy_with_argument_error
    Dir.mktmpdir do |dir|
      downloader = PinterestDL::Downloader.new(client: FakeClient.new, config: PinterestDL::Configuration.new)
      assert_raises(ArgumentError) do
        downloader.download_batch(['https://i.pinimg.com/originals/a.jpg'], dir: dir, collision_strategy: :unknown_mode)
      end
      assert_raises(ArgumentError) do
        downloader.download('https://i.pinimg.com/originals/a.jpg', path: File.join(dir, 'a.jpg'), collision_strategy: :bad)
      end
    end
  end

  def test_16_existing_file_behavior_for_rename_skip_and_overwrite_strategies
    new_jpeg = JPEG_DATA + '_NEW_CONTENT'.b
    original_jpeg = JPEG_DATA + '_ORIGINAL'.b

    Dir.mktmpdir do |dir|
      existing = File.join(dir, '0001.jpg')
      File.binwrite(existing, original_jpeg)
      client = FakeClient.new({ /pinimg/ => new_jpeg })
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new)

      skip_report = downloader.download_batch(['https://i.pinimg.com/originals/a.jpg'], dir: dir, collision_strategy: :skip)
      assert_equal [existing], skip_report.skipped
      assert_equal original_jpeg, File.binread(existing)

      rename_report = downloader.download_batch(['https://i.pinimg.com/originals/a.jpg'], dir: dir, collision_strategy: :rename)
      renamed_path = File.join(dir, '0001_1.jpg')
      assert_equal [renamed_path], rename_report.succeeded
      assert_equal original_jpeg, File.binread(existing)
      assert_equal new_jpeg, File.binread(renamed_path)

      overwrite_report = downloader.download_batch(['https://i.pinimg.com/originals/a.jpg'], dir: dir, collision_strategy: :overwrite)
      assert_equal [existing], overwrite_report.succeeded
      assert_equal new_jpeg, File.binread(existing)
    end
  end

  def test_17_failed_download_does_not_corrupt_preexisting_destination_file
    Dir.mktmpdir do |dir|
      existing_path = File.join(dir, 'precious.jpg')
      original_bytes = JPEG_DATA + '_SAFE'.b
      File.binwrite(existing_path, original_bytes)

      client = FakeClient.new(
        { /pinimg/ => '<!DOCTYPE html><html>Error</html>' },
        raw_headers: { /pinimg/ => { 'content-type' => 'text/html' } }
      )
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new)

      assert_raises(PinterestDL::InvalidMediaError) do
        downloader.download('https://i.pinimg.com/originals/bad.jpg', path: existing_path, overwrite: true)
      end

      assert File.exist?(existing_path)
      assert_equal original_bytes, File.binread(existing_path)
    end
  end

  def test_18_cleans_up_temporary_part_files_on_error_conditions
    Dir.mktmpdir do |dir|
      client = FakeClient.new(
        {
          'https://i.pinimg.com/originals/too_big.jpg' => ('x' * 500),
          'https://i.pinimg.com/originals/truncated.jpg' => JPEG_DATA.byteslice(0, 5)
        },
        raw_headers: {
          'https://i.pinimg.com/originals/truncated.jpg' => {
            'content-type' => 'image/jpeg',
            'content-length' => '200'
          }
        }
      )
      small_max_config = PinterestDL::Configuration.new(max_file_size: 100, resume: false)
      small_max_downloader = PinterestDL::Downloader.new(client: client, config: small_max_config)

      assert_raises(PinterestDL::FileTooLargeError) do
        small_max_downloader.download('https://i.pinimg.com/originals/too_big.jpg', path: File.join(dir, 'big.jpg'))
      end

      trunc_config = PinterestDL::Configuration.new(max_file_size: 300, resume: false)
      trunc_downloader = PinterestDL::Downloader.new(client: client, config: trunc_config)

      assert_raises(PinterestDL::IncompleteDownloadError) do
        trunc_downloader.download('https://i.pinimg.com/originals/truncated.jpg', path: File.join(dir, 'trunc.jpg'), resume: false)
      end

      assert_empty Dir.glob(File.join(dir, '*.part*'))
    end
  end

  def test_parses_human_readable_speed_limits
    downloader = PinterestDL::Downloader.new(client: FakeClient.new, config: PinterestDL::Configuration.new)
    assert_equal 512 * 1024, downloader.parse_speed_limit('512K')
    assert_equal 2 * 1024 * 1024, downloader.parse_speed_limit('2MB')
    assert_raises(ArgumentError) { downloader.parse_speed_limit('invalid_speed') }
  end

  def test_19_rejects_empty_download_body
    Dir.mktmpdir do |dir|
      client = FakeClient.new(
        { /pinimg/ => '' },
        raw_headers: { /pinimg/ => { 'content-type' => 'image/jpeg', 'content-length' => '0' } }
      )
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new(resume: false))
      path = File.join(dir, 'empty.jpg')

      assert_raises(PinterestDL::IncompleteDownloadError) do
        downloader.download('https://i.pinimg.com/originals/empty.jpg', path: path, resume: false)
      end
      refute File.exist?(path)
      assert_empty Dir.glob(File.join(dir, '*.part*'))
    end
  end

  def test_20_incomplete_stream_preserves_part_for_resume
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    payload = JPEG_DATA + ('A' * 20).b
    thread = Thread.new do
      sock = server.accept
      drain_headers(sock)
      headers = "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: #{payload.bytesize + 100}\r\nConnection: close\r\n\r\n"
      sock.write headers
      sock.write payload
      sock.close
    rescue StandardError
      nil
    end

    Dir.mktmpdir do |dir|
      config = PinterestDL::Configuration.new(allow_local_network: true, resume: true, max_retries: 0)
      config.logger.level = Logger::FATAL
      downloader = PinterestDL::Downloader.new(client: PinterestDL::Client.new(config: config), config: config)
      path = File.join(dir, 'partial.jpg')

      assert_raises(PinterestDL::IncompleteDownloadError) do
        downloader.download("http://127.0.0.1:#{port}/partial.jpg", path: path, resume: true)
      end
      assert_equal payload, File.binread("#{path}.part")
      refute File.exist?(path)
    end
  ensure
    thread&.kill
    server&.close
  end

  def test_21_progress_callback_failure_preserves_part_when_resuming
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    payload = JPEG_DATA + ('P' * 200).b
    thread = Thread.new do
      sock = server.accept
      drain_headers(sock)
      headers = "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n"
      sock.write headers
      sock.write payload
      sock.flush
      sleep 0.05
      sock.close
    rescue StandardError
      nil
    end

    Dir.mktmpdir do |dir|
      config = PinterestDL::Configuration.new(allow_local_network: true, resume: true, max_retries: 0)
      config.logger.level = Logger::FATAL
      downloader = PinterestDL::Downloader.new(client: PinterestDL::Client.new(config: config), config: config)
      path = File.join(dir, 'paused.jpg')
      paused = false

      error = assert_raises(PinterestDL::DownloadError) do
        downloader.download("http://127.0.0.1:#{port}/paused.jpg", path: path, resume: true) do |*_args|
          next if paused

          paused = true
          raise 'pause requested'
        end
      end
      assert_includes error.message, 'pause requested'
      assert File.exist?("#{path}.part")
      refute File.exist?(path)
    end
  ensure
    thread&.kill
    server&.close
  end

  def test_22_mid_stream_retry_replaces_partial_attempt
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    full = JPEG_DATA + ('R' * 200).b
    first = JPEG_DATA + ('X' * 50).b
    thread = Thread.new do
      sock = server.accept
      drain_headers(sock)
      sock.write "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
      sock.write "#{first.bytesize.to_s(16)}\r\n#{first}\r\n"
      sock.flush
      sock.close

      sock2 = server.accept
      drain_headers(sock2)
      sock2.write "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
      sock2.write "#{full.bytesize.to_s(16)}\r\n#{full}\r\n0\r\n\r\n"
      sock2.flush
      sock2.close
    rescue StandardError
      nil
    end

    Dir.mktmpdir do |dir|
      config = PinterestDL::Configuration.new(
        allow_local_network: true, resume: false, max_retries: 2, retry_wait: 0.01, retry_jitter: 0
      )
      config.logger.level = Logger::FATAL
      downloader = PinterestDL::Downloader.new(client: PinterestDL::Client.new(config: config), config: config)
      path = File.join(dir, 'retry.jpg')

      downloader.download("http://127.0.0.1:#{port}/retry.jpg", path: path, resume: false)
      assert_equal full, File.binread(path)
    end
  ensure
    thread&.kill
    server&.close
  end

  def test_23_concurrent_same_path_downloads_use_isolated_parts
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    payload_a = JPEG_DATA + ('A' * 600).b
    payload_b = JPEG_DATA + ('B' * 600).b
    a_paused = Queue.new
    release_a = Queue.new
    send_a_rest = Queue.new
    thread = Thread.new do
      sock_a = server.accept
      drain_headers(sock_a)
      sock_a.write "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: #{payload_a.bytesize}\r\nConnection: close\r\n\r\n"
      sock_a.write payload_a.byteslice(0, 500)
      sock_a.flush

      sock_b = server.accept
      drain_headers(sock_b)
      sock_b.write "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: #{payload_b.bytesize}\r\nConnection: close\r\n\r\n"
      sock_b.write payload_b
      sock_b.flush
      sock_b.close

      send_a_rest.pop
      sock_a.write payload_a.byteslice(500..-1)
      sock_a.flush
      sock_a.close
    rescue StandardError
      nil
    end

    Dir.mktmpdir do |dir|
      path = File.join(dir, 'same.jpg')
      config_a = PinterestDL::Configuration.new(allow_local_network: true, resume: true, max_retries: 0)
      config_b = PinterestDL::Configuration.new(allow_local_network: true, resume: true, max_retries: 0)
      config_a.logger.level = Logger::FATAL
      config_b.logger.level = Logger::FATAL
      downloader_a = PinterestDL::Downloader.new(client: PinterestDL::Client.new(config: config_a), config: config_a)
      downloader_b = PinterestDL::Downloader.new(client: PinterestDL::Client.new(config: config_b), config: config_b)
      result = {}
      paused = false

      thread_a = Thread.new do
        downloader_a.download("http://127.0.0.1:#{port}/a.jpg", path: path, resume: true) do |*_args|
          next if paused

          paused = true
          a_paused << true
          release_a.pop
        end
        result[:a] = :success
      rescue StandardError => e
        result[:a] = e
      end

      a_paused.pop
      thread_b = Thread.new do
        downloader_b.download("http://127.0.0.1:#{port}/b.jpg", path: path, resume: true)
        result[:b] = :success
      rescue StandardError => e
        result[:b] = e
      end

      assert thread_b.join(5), 'second download did not finish while first was paused'
      assert_equal :success, result[:b]
      assert_equal payload_b, File.binread(path)

      release_a << true
      send_a_rest << true
      assert thread_a.join(5), 'first download did not finish'
      assert_equal :success, result[:a]
      assert_equal payload_a, File.binread(path)
    end
  ensure
    thread&.kill
    server&.close
  end

  def test_24_resume_rejects_part_shrunk_during_mid_stream_retry
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    full = JPEG_DATA + ('S' * 100).b
    total_len = full.bytesize
    initial = full.byteslice(0, 20)
    first_chunk = full.byteslice(0, 5)
    rest = full.byteslice(20..-1)
    thread = Thread.new do
      sock = server.accept
      drain_headers(sock)
      sock.write "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
      sock.write "#{first_chunk.bytesize.to_s(16)}\r\n#{first_chunk}\r\n"
      sock.flush
      sock.close

      sock2 = server.accept
      drain_headers(sock2)
      sock2.write(
        "HTTP/1.1 206 Partial Content\r\nContent-Type: image/jpeg\r\n" \
        "Content-Range: bytes 20-#{total_len - 1}/#{total_len}\r\n" \
        "Content-Length: #{rest.bytesize}\r\nConnection: close\r\n\r\n#{rest}"
      )
      sock2.flush
      sock2.close
    rescue StandardError
      nil
    end

    Dir.mktmpdir do |dir|
      config = PinterestDL::Configuration.new(
        allow_local_network: true,
        resume: true,
        max_retries: 2,
        retry_wait: 0.01,
        retry_jitter: 0
      )
      config.logger.level = Logger::FATAL
      downloader = PinterestDL::Downloader.new(client: PinterestDL::Client.new(config: config), config: config)
      path = File.join(dir, 'shrunk.jpg')
      File.binwrite("#{path}.part", initial)

      error = assert_raises(PinterestDL::InvalidResponseError) do
        downloader.download("http://127.0.0.1:#{port}/shrunk.jpg", path: path, resume: true)
      end
      assert_includes error.message, 'part file'
      refute File.exist?(path)
      refute File.exist?("#{path}.part")
    end
  ensure
    thread&.kill
    server&.close
  end

  def test_25_direct_resume_rejects_part_shrunk_before_response
    Dir.mktmpdir do |dir|
      full = JPEG_DATA + ('T' * 80).b
      total_len = full.bytesize
      rest = full.byteslice(20..-1)
      path = File.join(dir, 'direct_shrunk.jpg')
      File.binwrite("#{path}.part", full.byteslice(0, 20))
      client = FakeClient.new(
        {
          /pinimg/ => proc do
            File.truncate("#{path}.part", 5)
            rest
          end
        },
        raw_headers: {
          /pinimg/ => {
            'status' => '206',
            'content-type' => 'image/jpeg',
            'content-range' => "bytes 20-#{total_len - 1}/#{total_len}",
            'content-length' => rest.bytesize.to_s
          }
        }
      )
      downloader = PinterestDL::Downloader.new(client: client, config: PinterestDL::Configuration.new(resume: true))

      error = assert_raises(PinterestDL::InvalidResponseError) do
        downloader.download('https://i.pinimg.com/originals/direct_shrunk.jpg', path: path, resume: true)
      end
      assert_includes error.message, 'part file'
      refute File.exist?(path)
      refute File.exist?("#{path}.part")
    end
  end

  def test_26_nested_same_thread_downloads_use_distinct_parts_and_release_lock
    Dir.mktmpdir do |dir|
      outer_url = 'https://i.pinimg.com/originals/outer.jpg'
      inner_url = 'https://i.pinimg.com/originals/inner.jpg'
      outer_body = JPEG_DATA + 'OUTER'.b
      inner_body = JPEG_DATA + 'INNER'.b
      client = FakeClient.new({ outer_url => outer_body, inner_url => inner_body })
      downloader = PinterestDL::Downloader.new(
        client: client,
        config: PinterestDL::Configuration.new(resume: false, verify_content_type: false)
      )
      path = File.join(dir, 'nested.jpg')
      nested = false

      downloader.download(outer_url, path: path, resume: false) do |*_args|
        next if nested

        nested = true
        key = File.expand_path(path)
        assert PinterestDL::Downloader.instance_variable_get(:@download_locks).key?(key)
        downloader.download(inner_url, path: path, resume: false)
        assert PinterestDL::Downloader.instance_variable_get(:@download_locks).key?(key), 'outer download lock was released early'
      end

      assert nested
      assert_equal outer_body, File.binread(path)
      locks = PinterestDL::Downloader.instance_variable_get(:@download_locks)
      refs = PinterestDL::Downloader.instance_variable_get(:@download_lock_refs)
      assert_nil locks[File.expand_path(path)]
      assert_nil refs[File.expand_path(path)]
    end
  end

  def test_27_stream_get_handles_nil_response_and_multiple_chunks
    client = Object.new
    client.define_singleton_method(:stream_get) do |_url, **_headers, &block|
      block.call('abc', nil)
      block.call('def', nil)
      nil
    end
    downloader = PinterestDL::Downloader.new(
      client: client,
      config: PinterestDL::Configuration.new(verify_content_type: false)
    )

    Dir.mktmpdir do |dir|
      path = File.join(dir, 'nil_response.bin')
      downloader.download('https://i.pinimg.com/originals/nil_response.bin', path: path, resume: false)

      assert_equal 'abcdef', File.binread(path)
      refute File.exist?("#{path}.part")
    end
  end

  def test_28_retry_throttles_cumulative_bandwidth_across_responses
    response_class = Class.new do
      attr_reader :code

      def initialize(code)
        @code = code
      end

      def [](_name)
        nil
      end
    end
    first_response = response_class.new('200')
    second_response = response_class.new('200')
    client_class = Class.new do
      def initialize(first, second)
        @first = first
        @second = second
      end

      def stream_get(_url, **)
        yield('a' * 100, @first)
        yield('b' * 200, @second)
        nil
      end
    end
    client = client_class.new(first_response, second_response)
    downloader = PinterestDL::Downloader.new(
      client: client,
      config: PinterestDL::Configuration.new(verify_content_type: false)
    )
    throttled = []
    downloader.define_singleton_method(:throttle_bandwidth) do |bytes, _started_at, _limit|
      throttled << bytes
    end

    Dir.mktmpdir do |dir|
      path = File.join(dir, 'throttled.bin')
      downloader.download(
        'https://i.pinimg.com/originals/throttled.bin',
        path: path,
        resume: false,
        max_speed: 100
      )

      assert_equal [100, 300], throttled
      assert_equal 'b' * 200, File.binread(path)
    end
  end
end

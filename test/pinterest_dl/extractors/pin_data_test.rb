# frozen_string_literal: true

require_relative '../../test_helper'

class PinDataExtractorTest < Minitest::Test
  include FixtureHelper

  def test_extracts_image_and_video_from_embedded_json
    html = <<~HTML
      <script id="__PWS_DATA__" type="application/json">
      {"props":{"initialReduxState":{"pins":{"123":{
        "id":"123",
        "title":"A cool pin",
        "description":"desc",
        "images":{"orig":{"url":"https://i.pinimg.com/originals/aa/bb/cc/img.jpg"}},
        "videos":{"video_list":{"V_720P":{"url":"https://v.pinimg.com/videos/mc/720p/clip.mp4"}}}
      }}}}}
      </script>
    HTML

    result = PinterestDL::Extractors::PinData.extract(html)
    assert_equal 'https://i.pinimg.com/originals/aa/bb/cc/img.jpg', result[:image_url]
    assert_equal 'https://v.pinimg.com/videos/mc/720p/clip.mp4', result[:video_url]
    assert_equal 'A cool pin', result[:title]
  end

  def test_returns_nil_video_for_image_only_pin
    html = <<~HTML
      <script id="__PWS_DATA__" type="application/json">
      {"pins":{"123":{"id":"123","images":{"orig":{"url":"https://i.pinimg.com/originals/x.jpg"}}}}}
      </script>
    HTML

    result = PinterestDL::Extractors::PinData.extract(html)
    assert_equal 'https://i.pinimg.com/originals/x.jpg', result[:image_url]
    assert_nil result[:video_url]
  end

  def test_returns_nil_when_no_embedded_script_present
    assert_nil PinterestDL::Extractors::PinData.extract('<html><body>nothing here</body></html>')
  end

  def test_returns_nil_when_embedded_script_is_not_valid_json
    html = '<script id="__PWS_DATA__" type="application/json">{not valid json</script>'
    assert_nil PinterestDL::Extractors::PinData.extract(html)
  end

  def test_ignores_css_or_unrelated_hashes_without_an_images_key
    html = <<~HTML
      <script id="__PWS_DATA__" type="application/json">
      {"styles": {"foo": "bar"}, "pins": {"1": {"images": {"orig": {"url": "https://i.pinimg.com/originals/real.jpg"}}}}}
      </script>
    HTML

    result = PinterestDL::Extractors::PinData.extract(html)
    assert_equal 'https://i.pinimg.com/originals/real.jpg', result[:image_url]
  end

  def test_extracts_from_relay_response_script_and_converts_hls
    html = <<~HTML
      <script data-relay-response="true" type="application/json">
      {"pin":{"id":"55","images":{"736x":{"url":"https://i.pinimg.com/736x/a.jpg"}},
       "videos":{"video_list":{"V_HLSV3":{"url":"https://v1.pinimg.com/videos/iht/hls/clip.m3u8"}}}}}
      </script>
    HTML
    result = PinterestDL::Extractors::PinData.extract(html, '55')
    assert_equal 'https://i.pinimg.com/736x/a.jpg', result[:image_url]
    assert_equal 'https://v1.pinimg.com/videos/iht/expMp4/clip_720w.mp4', result[:video_url]
  end

  def test_picks_highest_resolution_image_regardless_of_key_order
    pin = {
      'id' => '42',
      'images' => {
        '736x' => { 'url' => 'https://i.pinimg.com/736x/a.jpg', 'width' => 736, 'height' => 1104 },
        '1200x' => { 'url' => 'https://i.pinimg.com/1200x/a.jpg', 'width' => 1200, 'height' => 1800 },
        '236x' => { 'url' => 'https://i.pinimg.com/236x/a.jpg', 'width' => 236, 'height' => 354 }
      }
    }
    assert_equal 'https://i.pinimg.com/1200x/a.jpg', PinterestDL::Extractors::PinData.best_image_url(pin)
  end

  def test_handles_malformed_nested_media_and_creator_fields
    pin = {
      'id' => '9',
      'pinner' => [],
      'native_creator' => 'not-a-hash',
      'images' => [{ 'url' => 'https://i.pinimg.com/originals/list.jpg', 'width' => { 'x' => 1 }, 'height' => [] }],
      'videos' => []
    }

    assert_equal 'https://i.pinimg.com/originals/list.jpg', PinterestDL::Extractors::PinData.best_image_url(pin)
    assert_nil PinterestDL::Extractors::PinData.extract_creator(pin)
    assert_nil PinterestDL::Extractors::PinData.first_video_url(pin)

    pin['videos'] = {
      'video_list' => {
        'V_720P' => { 'url' => 'https://v.pinimg.com/videos/a.mp4', 'width' => { 'x' => 1 }, 'height' => [] }
      }
    }
    assert_equal 'https://v.pinimg.com/videos/a.mp4', PinterestDL::Extractors::PinData.first_video_url(pin)
  end

  def test_extracts_from_html_fixtures_across_pinterest_layouts
    pws = PinterestDL::Extractors::PinData.extract(read_fixture('pin_pws.html'), '445566')
    assert_equal 'https://i.pinimg.com/originals/aa/bb/cc/arch.png', pws[:image_url]
    assert_equal 'arch_studio', pws[:creator]

    relay = PinterestDL::Extractors::PinData.extract(read_fixture('pin_relay.html'), '778899')
    assert_equal 'https://i.pinimg.com/1200x/11/22/33/thumb.jpg', relay[:image_url]
    assert_equal 'https://v1.pinimg.com/videos/mc/720p/11/22/reel.mp4', relay[:video_url]

    next_data = PinterestDL::Extractors::PinData.extract(read_fixture('pin_next.html'), '990011')
    assert_equal 'https://i0.pinimg.com/736x/99/00/11/poster.jpg', next_data[:image_url]
    assert_equal 'NextJS Structured Pin', next_data[:title]
  end
end

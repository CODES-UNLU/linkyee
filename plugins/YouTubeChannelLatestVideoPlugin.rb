require_relative 'Plugin'
require 'nokogiri'
require 'time'

# Fetch the latest video for one or more YouTube channels.
# Uses YouTube's public Atom feed — no API key required.
#
# Each list item can be:
#   - A channel ID:   "UC_x5XG1OV2P6uZZ5FSM9Ttw"
#   - A handle:       "@GoogleDevelopers"
#   - A channel URL:  "https://www.youtube.com/@GoogleDevelopers"
#                     "https://www.youtube.com/channel/UC_x5XG1OV2P6uZZ5FSM9Ttw"
#
#   plugins:
#     - YouTubeChannelLatestVideoPlugin:
#         - "@GoogleDevelopers"
#         - "UC_x5XG1OV2P6uZZ5FSM9Ttw"
#
# To skip Shorts (only regular videos and live streams), use a Hash entry.
# The output key is still the channel:
#   plugins:
#     - YouTubeChannelLatestVideoPlugin:
#         - channel: "@GoogleDevelopers"
#           exclude_shorts: true
#
# Output (Hash<input, Hash>):
#   {
#     "@GoogleDevelopers" => {
#       "title"       => "...",
#       "url"         => "https://www.youtube.com/watch?v=...",
#       "video_id"    => "dQw4w9WgXcQ",
#       "thumbnail"   => "https://i.ytimg.com/vi/.../hqdefault.jpg",
#       "published"   => "2026-05-01",
#       "channel"     => "Google Developers"
#     }
#   }
#
# Use in Liquid:
#   <a href="{{ vars.YouTubeChannelLatestVideoPlugin['@GoogleDevelopers'].url }}">
#     {{ vars.YouTubeChannelLatestVideoPlugin['@GoogleDevelopers'].title }}
#   </a>
class YouTubeChannelLatestVideoPlugin < Plugin
  EMPTY = {
    'title' => '', 'url' => '', 'video_id' => '',
    'thumbnail' => '', 'published' => '', 'channel' => ''
  }.freeze

  def execute
    # Not `args`: it only unwraps lists, and entries here may be Hashes.
    Array(data).flatten.compact.each_with_object({}) do |entry, out|
      options = entry.is_a?(Hash) ? entry : { 'channel' => entry }
      input = options['channel']
      exclude_shorts = options['exclude_shorts'] == true
      key = exclude_shorts ? "yt-latest-no-shorts:#{input}" : "yt-latest:#{input}"
      out[input] = cache(key) { load_latest(input, exclude_shorts, cached_value(key)) } || EMPTY.dup
    end
  end

  private

  # YouTube intermittently rejects requests from CI runners. Retry, and always
  # log the final status so a failed fetch is visible in the build log.
  def fetch(url, headers: {}, attempts: 3)
    res = nil
    attempts.times do |i|
      sleep(i * 2) if i.positive?
      res = http_get(url, headers: headers)
      return res if res.is_a?(Net::HTTPSuccess)
    end
    log("GET #{url} failed after #{attempts} attempts (HTTP #{res&.code || 'no response'})")
    nil
  end

  # Last good value on disk, or nil.
  def cached_value(key)
    path = Plugin.disk_cache_path(key)
    File.exist?(path) ? JSON.parse(File.read(path)) : nil
  rescue JSON::ParserError
    nil
  end

  def load_latest(input, exclude_shorts, previous)
    channel_id = resolve_channel_id(input)
    return nil unless channel_id

    urls = feed_urls(channel_id, exclude_shorts)
    docs = urls.filter_map do |url|
      # A 404 can be legitimate: channels without live streams have no such feed.
      res = fetch(url)
      Nokogiri::XML(res.body) if res
    end
    return nil if docs.empty?

    channel = docs.first.at_xpath('//xmlns:feed/xmlns:author/xmlns:name')&.text.to_s.strip
    entry = docs.filter_map { |doc| doc.at_xpath('//xmlns:feed/xmlns:entry') }
                .max_by { |node| node.at_xpath('xmlns:published')&.text.to_s }
    return EMPTY.dup.merge('channel' => channel) unless entry

    video_id = entry.at_xpath('yt:videoId', 'yt' => 'http://www.youtube.com/xml/schemas/2015')&.text.to_s
    title = entry.at_xpath('xmlns:title')&.text.to_s.strip
    link = entry.at_xpath('xmlns:link')&.[]('href').to_s
    published = entry.at_xpath('xmlns:published')&.text.to_s

    # With a feed missing, an older video may look like the latest one. Returning
    # nil makes `cache` keep the newer value we already had.
    if docs.size < urls.size && previous && previous['published'].to_s > normalize_date(published)
      return nil
    end

    {
      'title' => title,
      'url' => link,
      'video_id' => video_id,
      'thumbnail' => video_id.empty? ? '' : "https://i.ytimg.com/vi/#{video_id}/hqdefault.jpg",
      'published' => normalize_date(published),
      'channel' => channel
    }
  end

  # The channel feed mixes in Shorts. YouTube also exposes auto-generated
  # playlists per content type: UULF… (videos) and UULV… (live streams).
  def feed_urls(channel_id, exclude_shorts)
    base = 'https://www.youtube.com/feeds/videos.xml'
    return ["#{base}?channel_id=#{channel_id}"] unless exclude_shorts

    suffix = channel_id.delete_prefix('UC')
    %w[UULF UULV].map { |prefix| "#{base}?playlist_id=#{prefix}#{suffix}" }
  end

  # Accept channel_id (UC…), handle (@name), or YouTube URL → channel_id.
  # Disk-cached so a network failure falls back to the last good UC ID;
  # on success the cache is overwritten with the freshly resolved value.
  def resolve_channel_id(input)
    cache("yt:resolve:#{input}") do
      str = input.to_s.strip
      return str if str.start_with?('UC') && str.length >= 20 && !str.include?('/')

      url = if str.start_with?('http')
              str
            elsif str.start_with?('@')
              "https://www.youtube.com/#{str}"
            else
              "https://www.youtube.com/@#{str}"
            end

      # `/channel/UC...` URLs are already a direct path.
      if (m = url.match(%r{youtube\.com/channel/(UC[^/?#]+)}))
        next m[1]
      end

      # YouTube's handle pages serve a stripped response to non-browser UAs.
      res = fetch(url, headers: { 'User-Agent' => 'Mozilla/5.0' })
      next nil unless res

      m = res.body.match(%r{youtube\.com/channel/(UC[A-Za-z0-9_-]{10,})}) ||
          res.body.match(/"channelId":"(UC[A-Za-z0-9_-]+)"/) ||
          res.body.match(%r{itemprop="channelId" content="(UC[A-Za-z0-9_-]+)"}) ||
          res.body.match(/(UC[A-Za-z0-9_-]{20,24})/)
      m && m[1]
    end
  end

  def normalize_date(raw)
    return '' if raw.to_s.empty?
    Time.parse(raw).strftime('%Y-%m-%d')
  rescue ArgumentError
    raw.to_s[0, 10]
  end
end

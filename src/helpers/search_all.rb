# POST /search/all runs one query across messages, users and channels. The response has one section per
# requested entity, always in the order messages, users, channels. Each section has its own `next` cursor,
# and a section that fails carries an `error` instead of results while the other sections load. When every
# requested section fails, the whole request fails.

SEARCH_ALL_ENTITIES = %w[messages users channels].freeze
SEARCH_ALL_DEFAULT_LIMIT = 10
SEARCH_ALL_MAX_LIMIT = 30
SEARCH_ALL_QUERY_MAX_LENGTH = 80
# The members of each channel result, and of each message result's channel with `messages_include_members`.
SEARCH_ALL_CHANNEL_MEMBER_LIMIT = 4
SEARCH_ALL_RETRYABLE_ERROR_CODES = %w[backend_unavailable backend_timeout].freeze
SEARCH_ALL_ERROR_MESSAGES = {
  'backend_unavailable' => 'search is temporarily unavailable',
  'backend_timeout' => 'search timed out',
  'unsupported' => 'search is not supported for this app',
  'internal_error' => 'search failed'
}.freeze

# The fields every user of the users section carries, like the backend's full user response.
SEARCH_ALL_USER_DEFAULTS = {
  'banned' => false,
  'invisible' => false,
  'language' => '',
  'online' => false,
  'role' => 'user',
  'shadow_banned' => false,
  'total_unread_count' => 0,
  'unread_channels' => 0,
  'unread_count' => 0,
  'unread_threads' => 0,
  'teams' => [],
  'blocked_user_ids' => [],
  'channel_mutes' => [],
  'devices' => [],
  'mutes' => []
}.freeze

def search_all(request_body:)
  json = request_body.empty? ? {} : JSON.parse(request_body)
  query = json['query'].to_s.strip
  limit = json['limit'].nil? ? SEARCH_ALL_DEFAULT_LIMIT : json['limit'].to_i
  error = search_all_request_error(json: json, query: query, limit: limit)
  halt(400, search_all_error(status: 400, code: 4, message: error)) if error

  entities = json['entities'].nil? ? SEARCH_ALL_ENTITIES : SEARCH_ALL_ENTITIES & json['entities']
  cursors = json['next'] || {}
  response = entities.to_h do |entity|
    failure = $search_all_failures[entity]
    next [entity, { 'error' => { 'code' => failure, 'message' => "#{entity} #{SEARCH_ALL_ERROR_MESSAGES[failure]}" } }] if failure

    # A cursor that does not hold a page restarts the section at the first page. The backend also adds a
    # `cursor_rejected` warning then, and rejects the request when every cursor is invalid; the mock does neither.
    offset = [cursors[entity].to_i, 0].max
    section = case entity
              when 'messages'
                search_all_messages(query: query, limit: limit, offset: offset, include_members: json['messages_include_members'])
              when 'users'
                search_all_users(query: query, limit: limit, offset: offset)
              else
                search_all_channels(query: query, limit: limit, offset: offset, match_member_names: json['channels_match_member_names'])
              end
    [entity, section]
  end
  halt_if_every_search_all_section_failed(response)

  response.merge('duration' => '7.11ms').to_s
end

def search_all_request_error(json:, query:, limit:)
  return 'query is required' if query.empty?
  return "query must be #{SEARCH_ALL_QUERY_MAX_LENGTH} characters or fewer" if query.length > SEARCH_ALL_QUERY_MAX_LENGTH

  entities = json['entities']
  return 'entities must not be empty when provided' if entities == []
  return "entities must be one of #{SEARCH_ALL_ENTITIES.join(', ')}" if entities && !(entities - SEARCH_ALL_ENTITIES).empty?
  return "limit must be between 1 and #{SEARCH_ALL_MAX_LIMIT}" unless limit.between?(1, SEARCH_ALL_MAX_LIMIT)

  unsupported = (json['next'] || {}).keys - SEARCH_ALL_ENTITIES
  return "next contains an unsupported entity \"#{unsupported.first}\"" unless unsupported.empty?

  nil
end

# Like the backend: 503 when a failure can be retried, else 500 for an internal error, else 403.
def halt_if_every_search_all_section_failed(response)
  codes = response.values.map { |section| section.dig('error', 'code') }
  return if codes.empty? || codes.any?(&:nil?)

  failures = response.map { |entity, section| "#{entity}=#{section['error']['code']}" }.join(', ')
  message = "all sections failed: #{failures}"
  if codes.any? { |code| SEARCH_ALL_RETRYABLE_ERROR_CODES.include?(code) }
    halt(503, search_all_error(status: 503, code: 132, message: message))
  elsif codes.include?('internal_error')
    halt(500, search_all_error(status: 500, code: -1, message: message))
  else
    halt(403, search_all_error(status: 403, code: 17, message: message))
  end
end

def search_all_error(status:, code:, message:)
  {
    code: code,
    message: "SearchAll failed with error: \"#{message}\"",
    StatusCode: status,
    duration: '0.10ms',
    more_info: 'https://getstream.io/chat/docs/api_errors_response',
    details: []
  }.to_json
end

# The section's `next` cursor is opaque to clients, so the mock uses the offset of the next page.
def search_all_page(items:, limit:, offset:)
  page = items[offset, limit] || []
  next_offset = offset + limit
  { items: page, next: next_offset < items.count ? next_offset.to_s : nil }
end

def search_all_channel_members(channel)
  (channel['members'] || []).first(SEARCH_ALL_CHANNEL_MEMBER_LIMIT)
end

def search_all_member?(channel)
  channel_member_ids(channel).include?(current_user['id'])
end

# Messages whose text matches the query, newest first, in the channels the user is a member of.
def search_all_messages(query:, limit:, offset:, include_members:)
  channels = $channel_list['channels'].select { |channel| search_all_member?(channel) }
  return {} if channels.empty?

  messages = search_messages(
    'filter_conditions' => { 'cid' => { '$in' => channels.map { |channel| channel['channel']['cid'] } } },
    'message_filter_conditions' => { 'text' => { '$q' => query } }
  ).sort_by { |message| message['created_at'] }.reverse
  page = search_all_page(items: messages, limit: limit, offset: offset)
  results = page[:items].map do |message|
    channel = channels.detect { |candidate| candidate['channel']['cid'] == message['cid'] }
    result_channel = channel['channel']
    result_channel = result_channel.merge('members' => search_all_channel_members(channel)) if include_members
    { 'message' => message.merge('channel' => result_channel) }
  end
  { 'results' => results, 'next' => page[:next] }.compact
end

# Users whose name or username matches the query, newest first. The mock has no user store, so the users
# are the app user and the members of every channel.
def search_all_users(query:, limit:, offset:)
  term = query.downcase
  member_users = $channel_list['channels'].flat_map { |channel| (channel['members'] || []).map { |member| member['user'] } }
  users = ([current_user] + member_users).compact.uniq { |user| user['id'] }.select do |user|
    [user['name'], user['username']].any? { |name| name.to_s.downcase.include?(term) }
  end
  users = users.sort_by { |user| [user['created_at'].to_s, user['id']] }.reverse
  page = search_all_page(items: users, limit: limit, offset: offset)
  { 'users' => page[:items].map { |user| SEARCH_ALL_USER_DEFAULTS.merge(user) }, 'next' => page[:next] }.compact
end

# Channels of the user whose name matches the query, or with `channels_match_member_names` the name of a
# member too, without messages and with their first members. Like the backend, `next` is present whenever
# the page is full, so the page after the last full one can be empty.
def search_all_channels(query:, limit:, offset:, match_member_names:)
  name_condition = { 'name' => { '$autocomplete' => query } }
  filter = if match_member_names
             { '$or' => [name_condition, { 'member.user.name' => { '$autocomplete' => query } }] }
           else
             name_condition
           end
  channels = queried_channels(filter).select { |channel| search_all_member?(channel) }
  page = channels[offset, limit] || []
  results = page.map do |channel|
    channel.merge('messages' => [], 'members' => search_all_channel_members(channel))
  end
  { 'channels' => results, 'next' => (page.count == limit ? (offset + limit).to_s : nil) }.compact
end

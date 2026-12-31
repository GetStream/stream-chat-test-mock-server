### Parameters
# `channels`: Integer - Channels count. Default 1
# `messages`: Integer - Messages count in every channel. Default 0
# `replies`: Integer - Replies count in every message. Default 0
# `attachments`: Boolean - Attachments included in every message. Default false
# `messages_text`: String - Text for all the channel messages
# `replies_text`: String - Text for all the thread messages
# `dm`: Boolean - Also seed a direct-message channel between the app user and
#                 the participant: exactly two members, a member-based cid and
#                 no name, which is how the backend models 1:1 channels. Default false
# `channel_names`: String - Comma-separated names for the first channels, in channel
#                  order ("1", "2", ...). Channels without an entry keep their
#                  positional name. Lets a test seed a name it can search for
# `channel_groups`: String - Comma-separated groups for the first channels, in the same
#                   order as `channel_names`, set as the custom `group` field that
#                   grouped channel queries read. Channels without an entry get no group
# `channel_days_ago`: String - Comma-separated ages in days for the first channels, in the same
#                     order as `channel_names`. Lets a test seed channels on both sides of a
#                     grouped `query_timestamp` cutoff. Channels without an entry are about
#                     11 days old. Seeded messages of an aged channel follow its own age.
#                     Messages are dated about 28 hours after the channel, so with
#                     `messages` a channel younger than that gets messages in the future
post '/mock' do
  channels_count = params[:channels].to_i || 1
  channel_names = (params[:channel_names] || '').split(',')
  channel_groups = (params[:channel_groups] || '').split(',')
  channel_days_ago = (params[:channel_days_ago] || '').split(',')
  aged_channel_ids = []
  messages_count = params[:messages].to_i || 0
  replies_count = params[:replies].to_i || 0

  timestamp = unique_date
  channel_timestamp = 0
  message_timestamp = 0
  reply_timestamp = 0

  $message_list = []
  $sync_events = []
  $channel_list['channels'] = []
  $channel_groups = []
  $reminders = []
  reset_scheduled_messages
  $polls = []
  $collections = {}
  $user_mutes = []
  $channel_mutes = []
  $blocked_users = []
  $block_hidden_channels = {}

  channels_count.downto(1) do |i|
    channel_id = SecureRandom.uuid
    channel_name = channel_names[i - 1] || i.to_s
    $current_channel_id = channel_id if i == 1
    days_ago = channel_days_ago[i - 1].to_s
    age_seconds = days_ago.empty? ? 1_000_000 : days_ago.to_i * 86_400
    aged_channel_ids << channel_id unless days_ago.empty?
    channel_timestamp = update_date(timestamp: timestamp, minus_seconds: (i * 600) + age_seconds)
    channel_template = Mocks.channels['channels'].first
    channel_template['channel']['last_message_at'] = channel_timestamp
    channel_template['channel']['id'] = channel_id
    set_channel_name(channel_template['channel'], channel_name)
    channel_group = channel_groups[i - 1].to_s
    set_channel_group(channel_template['channel'], channel_group) unless channel_group.empty?
    channel_template['channel']['cid'] = "messaging:#{channel_id}"
    channel_template['channel']['created_at'] = channel_timestamp
    channel_template['channel']['updated_at'] = channel_timestamp
    # Only the app user starts with a read entry (fully read, so seeded messages
    # render without an unread separator). The participant gets one on demand via
    # /participant/read: seeding it here would mark every seeded message as read
    # by the participant and flip the delivery status checkmarks.
    channel_template['read'] = []
    seed_read_state(channel: channel_template, user: current_user, last_read: timestamp)
    $channel_list['channels'] << channel_template
  end

  if params[:dm] == 'true'
    dm_id = "!members-#{SecureRandom.uuid}"
    dm_timestamp = update_date(timestamp: timestamp, minus_seconds: ((channels_count + 1) * 600) + 1_000_000)
    dm_channel = Mocks.channels['channels'].first
    dm_channel['channel']['id'] = dm_id
    dm_channel['channel']['cid'] = "messaging:#{dm_id}"
    remove_channel_name(dm_channel['channel'])
    dm_channel['channel']['last_message_at'] = dm_timestamp
    dm_channel['channel']['created_at'] = dm_timestamp
    dm_channel['channel']['updated_at'] = dm_timestamp
    dm_channel['members'] = dm_channel['members'].select do |member|
      [current_user['id'], Participant.user['id']].include?(member['user_id'])
    end
    dm_channel['channel']['member_count'] = dm_channel['members'].count
    dm_channel['read'] = []
    seed_read_state(channel: dm_channel, user: current_user, last_read: timestamp)
    $channel_list['channels'] << dm_channel
  end

  $channel_list['channels'].each do |channel|
    aged = aged_channel_ids.include?(channel['channel']['id'])
    message_base_timestamp = aged ? channel['channel']['created_at'] : channel_timestamp
    messages_count.times do |i|
      message_id = unique_id
      message_timestamp = update_date(timestamp: message_base_timestamp, plus_seconds: (i * 600) + 100_000)
      message_template = Mocks.message['message']
      message_template['cid'] = channel['channel']['cid']
      message_template['id'] = message_id
      message_template['created_at'] = message_timestamp
      message_template['updated_at'] = message_timestamp
      message_template['text'] = params[:messages_text] || (i + 1).to_s
      message_template['html'] = message_template['text'].to_html
      message_template['user'] = (i + 1).odd? ? current_user : Participant.user
      message_template['reply_count'] = replies_count
      message_template['attachments'] = mock_attachments(image: 1, video: 1, file: 1) if params[:attachments]
      channel['messages'] << message_template
      $message_list << message_template

      replies_count.times do |j|
        reply_timestamp = update_date(timestamp: message_timestamp, plus_seconds: (j * 600) + 300_000)
        reply_template = Mocks.message['message']
        reply_template['cid'] = channel['channel']['cid']
        reply_template['type'] = 'reply'
        reply_template['id'] = unique_id
        reply_template['parent_id'] = message_id
        reply_template['created_at'] = reply_timestamp
        reply_template['updated_at'] = reply_timestamp
        reply_template['text'] = params[:replies_text] || (j + 1).to_s
        reply_template['html'] = reply_template['text'].to_html
        reply_template['user'] = (j + 1).odd? ? current_user : Participant.user
        message_template['attachments'] = mock_attachments(image: 1, video: 1, file: 1) if params[:attachments]
        # Thread-only: tracked for the thread, not part of the channel's messages (as on the backend).
        $message_list << reply_template
      end
    end
    channel['channel']['last_message_at'] = message_timestamp if messages_count.positive?
    apply_scheduled_messages_settings(channel['channel'])
  end

  ''
end

post '/fail_messages' do
  $fail_messages = true
  ''
end

# Makes every image and file upload fail with a 400 until it is turned off.
### Parameters
# `fail`: Boolean - `false` turns the failure off. Default true
post '/fail_uploads' do
  $fail_uploads = params[:fail] != 'false'
  ''
end

# Makes every request to transcribe a message fail with a 400 until it is turned off.
### Parameters
# `fail`: Boolean - `false` turns the failure off. Default true
# `delay`: Integer - Seconds to hold each request before it fails, so a test can check the state in between. Default 0
post '/fail_transcriptions' do
  $fail_transcriptions = params[:fail] != 'false'
  $fail_transcriptions_delay = params[:delay].to_i
  ''
end

# Finishes the pending transcripts of the last message that has any: a transcript stays pending until
# this is called. The request body is the text; an empty one is a recording without speech.
### Parameters
# `error`: String - Fail the transcripts with this error instead: too_large, unsupported_format or unavailable
post '/finish_transcription' do
  error = params[:error]
  halt(400, { message: "unsupported error #{error}" }.to_s) unless error.nil? || TRANSCRIPT_ERRORS.include?(error)

  message = $message_list.reverse.find { |msg| msg['deleted_at'].nil? && pending_recordings(msg).any? }
  halt(400, { message: 'no pending transcript' }.to_s) unless message

  finish_transcription(message: message, text: request.body.read, error: error)
  ''
end

# Makes sections of POST /search/all fail with their own error, while the other sections load. When every
# requested section fails, the whole request fails, like on the backend. Each call replaces the previous one.
### Parameters
# `entities`: String - Comma-separated sections to fail: messages, users, channels. Empty turns the failures off.
#                      An unknown section is rejected with a 400
# `code`: String - The section error code: backend_unavailable, backend_timeout, unsupported or internal_error.
#                  Default backend_unavailable
post '/fail_search_all' do
  code = params[:code] || 'backend_unavailable'
  halt(400, { message: "unsupported code #{code}" }.to_s) unless SEARCH_ALL_ERROR_MESSAGES.key?(code)

  entities = (params[:entities] || '').split(',').map(&:strip).reject(&:empty?)
  unknown = entities - SEARCH_ALL_ENTITIES
  halt(400, { message: "unsupported entities #{unknown.join(', ')}" }.to_s) unless unknown.empty?

  $search_all_failures = entities.to_h { |entity| [entity, code] }
  ''
end

post '/freeze_messages' do
  $freeze_messages = true
  ''
end

post '/delay_messages' do
  $delay_messages = params[:delay].to_i.positive? ? params[:delay].to_i : 5
  ''
end

# Delays every channel list query, so a test can act while the channel list is loading.
post '/delay_channel_list' do
  $delay_channel_list = params[:delay].to_i.positive? ? params[:delay].to_i : 5
  ''
end

# Switches the app user, so a test can log the app in as a second user after logging out.
# From then on the connection `me`, `current_user` and the author of the messages the app
# sends are this user, and the user joins every channel with a fully read state, like a
# member on the backend. The previous app user stays a member.
### Parameters
# `id`: String - Id of the user the app logs in as
# `name`: String - Name of that user
post '/app_user' do
  halt(400, { message: 'id is required' }.to_s) if params[:id].to_s.empty?

  previous_user_id = current_user['id']
  $app_user = { 'id' => params[:id], 'name' => params[:name] || params[:id] }
  user = Mocks.message['message']['user'].merge($app_user)
  $channel_list['channels'].each do |channel|
    previous_member = channel['members'].detect { |member| member['user_id'] == previous_user_id }
    next unless previous_member

    member = channel['members'].detect { |m| m['user_id'] == user['id'] }
    unless member
      member = previous_member.merge('user_id' => user['id'], 'user' => previous_member['user'].merge($app_user))
      channel['members'] << member
      channel['channel']['member_count'] = channel['members'].count
    end
    channel['membership'] = member if channel['membership']
    seed_read_state(channel: channel, user: user, last_read: unique_date) unless find_read_state(channel: channel, user_id: user['id'])
  end
  ''
end

# Truncates the current channel as a server-side action, reusing the same helper
# as the client-initiated truncate endpoint. The app under test only receives the
# `channel.truncated` websocket event (and the system message when requested).
post '/truncate_channel' do
  request_body = params[:with_message] == 'true' ? '{"message":{}}' : ''
  truncate_channel(channel_id: $current_channel_id, request_body: request_body)
  ''
end

# Adds or removes a member on the current channel as a server-side action, reusing
# the same helper as the client-initiated channel update endpoint. The app under test
# receives the `member.added`/`member.removed` and `channel.updated` websocket events.
post '/add_member' do
  update_members(channel_id: $current_channel_id, request_body: { add_members: [params[:user_id]] }.to_json)
  ''
end

post '/remove_member' do
  update_members(channel_id: $current_channel_id, request_body: { remove_members: [params[:user_id]] }.to_json)
  ''
end

# Mutes the current channel for the app user as a server-side action (e.g. from another
# device). The app under test only receives the `notification.channel_mutes_updated` event.
post '/mute_channel' do
  mute_channel(channel_cids: ["messaging:#{$current_channel_id}"])
  ''
end

# The channel a server-side action is about: the one with the `channel_name` param, or the current one.
def requested_channel
  channel = params[:channel_name] ? find_channel_by_name(params[:channel_name]) : find_channel_by_id($current_channel_id)
  halt(400, { message: 'channel not found' }.to_s) unless channel
  channel
end

# The `/user` endpoints are the app user's actions on another device. The app under test only
# receives their events.

# Marks the channel unread without a message (soft unread).
### Parameters
# `channel_name`: String - Act on the channel with this name instead of the current channel
post '/user/soft_unread' do
  soft_unread_channel_as_app_user(requested_channel)
  ''
end

# Marks the channel read.
### Parameters
# `channel_name`: String - Act on the channel with this name instead of the current channel
post '/user/read' do
  read_channel_as_app_user(requested_channel)
  ''
end

# Sends the request body as a message, without marking the channel read.
### Parameters
# `channel_name`: String - Act on the channel with this name instead of the current channel
post '/user/message' do
  message = { 'id' => unique_id, 'text' => request.body.read, 'attachments' => [] }
  post_message(message: message, channel_id: requested_channel['channel']['id'])
  ''
end

# Reacts to the last message of the channel that isn't deleted.
### Parameters
# `channel_name`: String - Act on the channel with this name instead of the current channel
# `type`: String - Reaction type. Default `like`
post '/user/reaction' do
  message = channel_visible_messages(cid: requested_channel['channel']['cid']).reverse.find { |msg| msg['deleted_at'].nil? }
  halt(400, { message: 'no message to react to' }.to_s) unless message

  create_reaction(type: params[:type] || 'like', message_id: message['id'])
  ''
end

# Seeds a server-side reminder on the last message for the app user, so tests can
# open the reminders screen without creating the reminder through the app.
### Parameters
# `remind_at`: Integer - Offset in seconds from now for the scheduled reminder.
#                        Omit it for a save-for-later reminder without a due date.
post '/create_reminder' do
  remind_at = params[:remind_at] ? update_date(timestamp: unique_date, plus_seconds: params[:remind_at].to_i) : nil
  create_reminder(message_id: last_message_id, remind_at: remind_at)
  ''
end

# Sends every pending scheduled message of the app user, as when its time arrives. Each one
# emits `message.new` and `scheduled_message.sent`.
post '/send_scheduled_messages' do
  $scheduled_messages.select { |scheduled| pending_scheduled_message?(scheduled) }.each do |scheduled|
    send_scheduled_message(scheduled)
  end
  ''
end

# Fails a scheduled message, as the backend does when it cannot send it.
### Parameters
# `id`: String - Id of the scheduled message. Default: the last one scheduled
# `failure_reason`: String - Why it failed, for example `banned` or `no_permission`. Default `banned`
post '/fail_scheduled_message' do
  scheduled = params[:id] ? find_scheduled_message(params[:id]) : $scheduled_messages.reverse.detect { |s| pending_scheduled_message?(s) }
  halt(400, { message: 'scheduled message not found' }.to_s) unless scheduled

  fail_scheduled_message(scheduled, failure_reason: params[:failure_reason] || 'banned')
  ''
end

# Sets how many pending scheduled messages the app user can have in one channel. One more
# fails with `scheduled_limit_channel` (117). Without `in_config`, the channel config is not
# changed, like a config the client loaded before the change. With `in_config`, its
# `scheduled_messages_max_per_channel` has the new limit too. Both are reset to 10 by /mock.
### Parameters
# `limit`: Integer - The limit per channel
# `in_config`: Boolean - Whether the channel config tells the new limit. Default false
post '/scheduled_messages_limit' do
  $scheduled_messages_channel_limit = params[:limit].to_i
  if params[:in_config].to_s.casecmp('true').zero?
    $scheduled_messages_config_limit = $scheduled_messages_channel_limit
    $channel_list['channels'].each { |channel| apply_scheduled_messages_settings(channel['channel']) }
  end
  ''
end

# Turns scheduled messages off for the app, like the app flag on the backend: every channel
# loses the `schedule-message` capability and the limit in its config, and scheduling or editing fails with
# `scheduled_messages_disabled` (114). Turned back on by /mock.
post '/disable_scheduled_messages' do
  $scheduled_messages_enabled = false
  $channel_list['channels'].each { |channel| apply_scheduled_messages_settings(channel['channel']) }
  ''
end

# The id of the direct message channel `/mock` creates with `dm=true`.
def direct_message_channel_id
  id = $channel_list['channels'].map { |c| c['channel']['id'] }.detect { |cid| cid.start_with?('!members-') }
  halt(400, { message: 'no direct message channel' }.to_s) unless id
  id
end

# Creates a scheduled message in the current channel as a server-side action, like the app
# user scheduling it on another device. The app under test only receives the
# `scheduled_message.created` event.
### Parameters
# `text`: String - Text of the message. Default `Scheduled`
# `scheduled_at`: Integer - Offset in seconds from now for the send time. Default 3600
# `parent_id`: String - Id of the thread parent message, to schedule a thread reply
# `dm`: Boolean - Schedule it in the direct message channel of `/mock` with `dm=true` instead
post '/create_scheduled_message' do
  content = { 'text' => params[:text] || 'Scheduled' }
  content['parent_id'] = params[:parent_id] if params[:parent_id]
  offset = params[:scheduled_at] ? params[:scheduled_at].to_i : 3600
  channel_id = params[:dm] == 'true' ? direct_message_channel_id : $current_channel_id
  store_scheduled_message(
    id: unique_id,
    cid: "messaging:#{channel_id}",
    content: scheduled_message_content(content),
    scheduled_at: round_send_at(Time.now.utc + offset, Time.now.utc).strftime(time_format)
  )
  ''
end

# Creates a collection, or replaces the custom data of an existing one. The request body is the custom data as
# JSON. No event is sent: the app under test gets the new data when it loads the message again.
### Parameters
# `ref`: String - Reference of the collection, as `name:id`
post '/save_collection' do
  save_collection(ref: params[:ref], custom: JSON.parse(request.body.read))
  ''
end

# Deletes a collection. Messages keep the reference and get the collection as `notfound`. No event is sent.
### Parameters
# `ref`: String - Reference of the collection, as `name:id`
post '/delete_collection' do
  delete_collection(params[:ref])
  ''
end

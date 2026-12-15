get '/ping' do
  halt(200)
end

# Android calls the v2 REST paths while its websocket is still v1, so a v1 run also takes v2-encoded
# requests. Their nested custom data is flattened back before any handler reads the body, so what the
# server stores stays v1-shaped for the v1 socket, and the answer gets the v2 shape back. The guest
# handler already speaks both shapes.
before '/api/v2/*' do
  next if $api_version == :v2 || request.path_info == '/api/v2/guest'

  request.body.rewind
  json = begin
    JSON.parse(request.body.read)
  rescue JSON::ParserError
    nil
  end
  request.env['rack.input'] = StringIO.new(flatten_custom(json).to_json) if json
end

after '/api/v2/*' do
  next if $api_version == :v2 || request.path_info == '/api/v2/guest'

  json = begin
    JSON.parse(Array(response.body).join)
  rescue JSON::ParserError
    nil
  end
  body JSON.pretty_generate(nest_v2_custom(json)) if json.kind_of?(Hash)
end

# A run with nanosecond timestamps takes them in requests too: they are turned back into the date
# strings the handlers store, and every JSON answer carries nanoseconds again.
before do
  next unless $ns_timestamps

  request.body.rewind
  json = begin
    JSON.parse(request.body.read)
  rescue JSON::ParserError
    nil
  end
  request.env['rack.input'] = StringIO.new(from_ns_timestamps(json).to_json) if json
  request.body.rewind
end

after do
  next unless $ns_timestamps

  json = begin
    JSON.parse(Array(response.body).join)
  rescue JSON::ParserError
    nil
  end
  body JSON.pretty_generate(to_ns_timestamps(json)) if json.kind_of?(Hash) || json.kind_of?(Array)
end

# Connect to WebSocket (v1). The client authenticates through the connect URL and takes
# a health.check carrying `me` as its first frame.
get '/connect' do
  if Faye::WebSocket.websocket?(request.env)
    $ws_protocol = :v1
    $ws_authenticated = true
    ws = $ws = Faye::WebSocket.new(request.env)
    ws.on(:open) { |_| send_health_check }
    ws.on(:close) { $ws = nil if $ws.equal?(ws) }
    ws.rack_response
  end
end

# Connect to WebSocket (v2). The client sends one text frame
# {"token": …, "user_details": …, "products": ["chat"]} after the upgrade and the server
# answers with connection.ok, followed by the periodic health checks.
get '/api/v2/connect' do
  if Faye::WebSocket.websocket?(request.env)
    $ws_protocol = :v2
    $ws_authenticated = false
    ws = $ws = Faye::WebSocket.new(request.env)
    ws.on(:message) do |event|
      next if $ws_authenticated
      next unless websocket_auth_frame?(event.data)

      $ws_authenticated = true
      send_connection_ok
    end
    ws.on(:close) do
      next unless $ws.equal?(ws)

      $ws = nil
      $ws_authenticated = false
    end
    ws.rack_response
  end
end

# Show WebSocket connection status
get '/ws/status' do
  { connected: !$ws.nil? }.to_json
end

# Synchronize: replay the events broadcast since `last_sync_at` for the requested channels,
# so a client that missed live events while its socket was down recovers them on reconnect.
# The v2 route receives `with_inaccessible_cids`, `watch` and `connection_id` as query params;
# they need no handling because the server never revokes channel access.
['/sync', '/api/v2/chat/sync'].each do |sync|
  post sync do
    body = request.body.read
    json = body.empty? ? {} : JSON.parse(body)
    cids = json['channel_cids'] || []
    last_sync_at = json['last_sync_at']
    events = $sync_events.select do |event|
      cids.include?(event['cid']) && event_after_sync?(event['created_at'], last_sync_at)
    end
    { events: events, inaccessible_cids: [], duration: '7.11ms' }.to_s
  end
end

# Show channel list
get '/channels' do
  sleep($delay_channel_list) if $delay_channel_list
  sync_channels
  paginate_channel_list(payload: params[:payload])
end

['/channels', '/api/v2/chat/channels'].each do |channels|
  # Show channel list (post request). Android sends the query as the request body,
  # while iOS sends it as the `payload` query parameter.
  post channels do
    sleep($delay_channel_list) if $delay_channel_list
    sync_channels
    body = request.body.read
    paginate_channel_list(payload: params[:payload] || (body unless body.empty?))
  end

  # Show grouped channel list
  post "#{channels}/grouped" do
    body = request.body.read
    json = body.empty? ? {} : JSON.parse(body)
    halt(400, { message: 'at least one group is required' }.to_s) if json['groups'].to_h.empty?
    error = grouped_request_error(json)
    halt(400, { message: error }.to_s) if error

    query_grouped_channels(groups: json['groups'], limit: json['limit'], sort: json['sort'])
  end

  # Show channel info
  post "#{channels}/:channel_type/:channel_id/query" do
    paginate_message_list(params: params, request_body: request.body.read)
  end

  # Send event
  post "#{channels}/messaging/:channel_id/event" do
    json = JSON.parse(request.body.read)
    create_event(type: json['event']['type'], channel_id: params[:channel_id], parent_id: json['event']['parent_id'])
  end

  # Mark channel read
  post "#{channels}/messaging/:channel_id/read" do
    channel = find_channel_by_id(params[:channel_id])
    halt(400, { message: "channel #{params[:channel_id]} not found" }.to_s) unless channel

    read = mark_channel_read(channel: channel, user: current_user)
    broadcast_event(
      'type' => 'notification.mark_read',
      'created_at' => unique_date,
      'cid' => channel['channel']['cid'],
      'channel_type' => 'messaging',
      'channel_id' => params[:channel_id],
      'channel' => channel['channel'],
      'user' => current_user,
      'last_read_message_id' => read['last_read_message_id'],
      'unread_messages' => 0,
      **unread_counts
    )
    # Like the backend, message.read names the last read message too.
    create_event(type: 'message.read', channel_id: params[:channel_id], last_read_message_id: read['last_read_message_id'])
  end

  # Mark all channels read. The backend sends a single notification.mark_read
  # without a channel, which is how clients recognize a mark-all-read.
  post "#{channels}/read" do
    queried_channels(nil).each { |channel| mark_channel_read(channel: channel, user: current_user) }
    broadcast_event(
      'type' => 'notification.mark_read',
      'created_at' => unique_date,
      'user' => current_user,
      **unread_counts
    )
    { duration: '7.11ms' }.to_s
  end

  # Mark channel unread from a message on
  post "#{channels}/messaging/:channel_id/unread" do
    json = JSON.parse(request.body.read)
    channel = find_channel_by_id(params[:channel_id])
    halt(400, { message: "channel #{params[:channel_id]} not found" }.to_s) unless channel

    read = mark_channel_unread(channel: channel, user: current_user, message_id: json['message_id'])
    halt(400, { message: "message #{json['message_id']} not found" }.to_s) unless read

    broadcast_event(
      'type' => 'notification.mark_unread',
      'created_at' => unique_date,
      'cid' => channel['channel']['cid'],
      'channel_type' => 'messaging',
      'channel_id' => params[:channel_id],
      'user' => current_user,
      'first_unread_message_id' => json['message_id'],
      'last_read_message_id' => read['last_read_message_id'],
      'last_read_at' => read['last_read'],
      'unread_messages' => read['unread_messages'],
      **unread_counts
    )
    { duration: '7.11ms' }.to_s
  end
end

# Get or create distinct channel (v2)
post '/api/v2/chat/channels/:channel_type/query' do
  body = request.body.read
  json = body.empty? ? {} : JSON.parse(body)
  member_ids = (json.dig('data', 'members') || []).map { |member| member['user_id'] }.compact
  channel = $channel_list['channels'].detect do |candidate|
    candidate_member_ids = (candidate['members'] || []).map { |member| member['user_id'] || member.dig('user', 'id') }
    candidate_member_ids.compact.sort == member_ids.sort
  end
  halt(400, { message: 'distinct channel not found' }.to_s) if member_ids.empty? || channel.nil?

  paginate_message_list(
    params: params.merge('channel_id' => channel['channel']['id']),
    request_body: body
  )
end

# Mark channels delivered
['/channels/delivered', '/api/v2/chat/channels/delivered'].each do |delivered_path|
  post delivered_path do
    { duration: '7.11ms' }.to_s
  end
end

# Send message
post '/channels/messaging/:channel_id/message' do
  create_message(request_body: request.body.read, channel_id: params[:channel_id])
end

# Send message (v2)
post '/api/v2/chat/channels/messaging/:channel_id/message' do
  create_message(request_body: request.body.read, channel_id: params[:channel_id])
end

# Get message
['/messages/:message_id', '/api/v2/chat/messages/:message_id'].each do |message_path|
  get message_path do
    message = find_message_by_id(params[:message_id])
    { message: message_with_channel(message), duration: '7.11ms' }.to_s
  end
end

# Update message
post '/messages/:message_id' do
  update_message(request_body: request.body.read, params: params)
end

# Update message (v2)
post '/api/v2/chat/messages/:message_id' do
  update_message(request_body: request.body.read, params: params)
end

# Delete message
delete '/messages/:message_id' do
  update_message(request_body: request.body.read, params: params, delete: true)
end

# Delete message (v2)
delete '/api/v2/chat/messages/:message_id' do
  update_message(request_body: request.body.read, params: params, delete: true)
end

# Edit or pin message
put '/messages/:message_id' do
  update_message(request_body: request.body.read, params: params)
end

# Edit or pin message (v2)
put '/api/v2/chat/messages/:message_id' do
  update_message(request_body: request.body.read, params: params)
end

# Create draft message
post '/channels/messaging/:channel_id/draft' do
  create_draft(channel_id: params[:channel_id], request_body: request.body.read)
end

# Create draft message (v2)
post '/api/v2/chat/channels/messaging/:channel_id/draft' do
  create_draft(channel_id: params[:channel_id], request_body: request.body.read)
end

# Delete draft message
delete '/channels/messaging/:channel_id/draft' do
  delete_draft(channel_id: params[:channel_id], params: params)
end

# Delete draft message (v2)
delete '/api/v2/chat/channels/messaging/:channel_id/draft' do
  delete_draft(channel_id: params[:channel_id], params: params)
end

# Send giphy
post '/messages/:message_id/action' do
  create_giphy(request_body: request.body.read, message_id: params[:message_id])
end

# Send giphy (v2)
post '/api/v2/chat/messages/:message_id/action' do
  create_giphy(request_body: request.body.read, message_id: params[:message_id])
end

# Send image
post '/channels/messaging/:channel_id/image' do
  halt(400, upload_error('image')) if $fail_uploads
  upload_response('image').to_json
end

# Send file
post '/channels/messaging/:channel_id/file' do
  halt(400, upload_error('file')) if $fail_uploads
  upload_response(uploaded_file_type).to_json
end

# Send image (v2)
post '/api/v2/chat/channels/messaging/:channel_id/image' do
  halt(400, upload_error('image')) if $fail_uploads
  upload_response('image').to_json
end

# Send file (v2)
post '/api/v2/chat/channels/messaging/:channel_id/file' do
  halt(400, upload_error('file')) if $fail_uploads
  upload_response(uploaded_file_type).to_json
end

# Send reaction
post '/messages/:message_id/reaction' do
  create_reaction(type: JSON.parse(request.body.read)['reaction']['type'], message_id: params[:message_id])
end

# Send reaction (v2)
post '/api/v2/chat/messages/:message_id/reaction' do
  create_reaction(type: JSON.parse(request.body.read)['reaction']['type'], message_id: params[:message_id])
end

# Delete reaction
delete '/messages/:message_id/reaction/:reaction_type' do
  create_reaction(type: params[:reaction_type], message_id: params[:message_id], delete: true)
end

# Delete reaction (v2)
delete '/api/v2/chat/messages/:message_id/reaction/:reaction_type' do
  create_reaction(type: params[:reaction_type], message_id: params[:message_id], delete: true)
end

# Truncate channel
post '/channels/messaging/:channel_id/truncate' do
  truncate_channel(channel_id: params[:channel_id], request_body: request.body.read)
end

# Truncate channel (v2)
post '/api/v2/chat/channels/messaging/:channel_id/truncate' do
  truncate_channel(channel_id: params[:channel_id], request_body: request.body.read)
end

# Add/remove channel member
post '/channels/messaging/:channel_id' do
  update_members(channel_id: params[:channel_id], request_body: request.body.read)
end

# Add/remove channel member (v2)
post '/api/v2/chat/channels/messaging/:channel_id' do
  update_members(channel_id: params[:channel_id], request_body: request.body.read)
end

# Delete channel
['/channels/messaging/:channel_id', '/api/v2/chat/channels/messaging/:channel_id'].each do |channel_path|
  delete channel_path do
    channel = find_channel_by_id(params[:channel_id])
    halt(400, { message: "channel #{params[:channel_id]} not found" }.to_s) unless channel

    timestamp = unique_date
    channel['channel']['deleted_at'] = timestamp
    $channel_list['channels'].delete(channel)
    $message_list.delete_if { |msg| msg['cid'] == channel['channel']['cid'] }
    fail_channel_scheduled_messages(channel['channel']['cid'])
    # The participant and chat robots act on the current channel; leaving the pointer
    # on the deleted channel would break every robot call after the deletion.
    if params[:channel_id] == $current_channel_id
      $current_channel_id = $channel_list['channels'].first&.dig('channel', 'id')
    end

    broadcast_event(
      'type' => 'channel.deleted',
      'created_at' => timestamp,
      'cid' => channel['channel']['cid'],
      'channel_type' => 'messaging',
      'channel_id' => params[:channel_id],
      'channel' => channel['channel'],
      'user' => current_user
    )
    { channel: channel['channel'], duration: '7.11ms' }.to_s
  end
end

# Show pinned messages. v1 sends the options as a JSON `payload`, v2 as plain query params.
['/channels/messaging/:channel_id/pinned_messages', '/api/v2/chat/channels/messaging/:channel_id/pinned_messages'].each do |pinned_path|
  get pinned_path do
    payload = params[:payload] ? JSON.parse(params[:payload]) : {}
    limit = params[:limit] || payload['limit']
    pinned_messages = $message_list.select do |msg|
      msg['cid'] == "messaging:#{params[:channel_id]}" && msg['pinned']
    end
    pinned_messages = pinned_messages.last(limit.to_i) if limit
    { messages: pinned_messages, duration: '7.11ms' }.to_s
  end
end

# Search messages
['/search', '/api/v2/chat/search'].each do |search_path|
  get search_path do
    payload = JSON.parse(params[:payload])
    results = search_messages(payload).map do |msg|
      # The backend embeds the message's channel, which clients need to open a result.
      channel = find_channel_by_id(msg['cid'].split(':').last)
      { message: channel ? msg.merge('channel' => channel['channel']) : msg }
    end
    { results: results, duration: '7.11ms' }.to_s
  end
end

# Search messages, users and channels at once
['/search/all', '/api/v2/chat/search/all'].each do |search_all_path|
  post search_all_path do
    search_all(request_body: request.body.read)
  end
end

# Show thread list
post '/threads' do
  body = request.body.read
  json = body.empty? ? {} : JSON.parse(body)
  query_threads(reply_limit: (json['reply_limit'] || 2).to_i)
end

# Show thread list (v2)
post '/api/v2/chat/threads' do
  body = request.body.read
  json = body.empty? ? {} : JSON.parse(body)
  query_threads(reply_limit: (json['reply_limit'] || 2).to_i)
end

# Query message reactions
['/messages/:message_id/reactions', '/api/v2/chat/messages/:message_id/reactions'].each do |reactions_path|
  post reactions_path do
    body = request.body.read
    json = body.empty? ? {} : JSON.parse(body)
    filter_type = json.dig('filter', 'type')
    filter_type = filter_type.values.first if filter_type.kind_of?(Hash)
    message = find_message_by_id(params[:message_id])
    halt(400, { message: "message #{params[:message_id]} not found" }.to_s) unless message

    reactions = message['latest_reactions'] || []
    reactions = reactions.select { |reaction| reaction['type'] == filter_type } if filter_type
    { reactions: reactions, duration: '7.11ms' }.to_s
  end
end

# Flag message or user
post '/moderation/flag' do
  flag_target(request_body: request.body.read)
end

# Unflag message or user
post '/moderation/unflag' do
  flag_target(request_body: request.body.read)
end

# Mute user
post '/moderation/mute' do
  mute_user(target_id: JSON.parse(request.body.read)['target_id'])
end

# Unmute user
post '/moderation/unmute' do
  unmute_user(target_id: JSON.parse(request.body.read)['target_id'])
end

# The channel(s) a mute request targets: `channel_cids`, or the single `channel_cid` some clients send.
def requested_channel_cids(request_body)
  json = JSON.parse(request_body)
  json['channel_cids'] || [json['channel_cid']].compact
end

# Mute channel
['/moderation/mute/channel', '/api/v2/chat/moderation/mute/channel'].each do |mute_path|
  post mute_path do
    mute_channel(channel_cids: requested_channel_cids(request.body.read))
  end
end

# Unmute channel
['/moderation/unmute/channel', '/api/v2/chat/moderation/unmute/channel'].each do |unmute_path|
  post unmute_path do
    unmute_channel(channel_cids: requested_channel_cids(request.body.read))
  end
end

# Block user
post '/users/block' do
  block_user(blocked_user_id: JSON.parse(request.body.read)['blocked_user_id'])
end

# Unblock user
post '/users/unblock' do
  unblock_user(blocked_user_id: JSON.parse(request.body.read)['blocked_user_id'])
end

# Show blocked users
get '/users/block' do
  { blocks: $blocked_users, duration: '7.11ms' }.to_s
end

# Flag message or user (v2)
post '/api/v2/moderation/flag' do
  flag_target(request_body: request.body.read)
end

# Mute users (v2). The v2 request carries `target_ids`; v1 a single `target_id`.
post '/api/v2/moderation/mute' do
  target_ids = JSON.parse(request.body.read)['target_ids'] || []
  halt(400, { message: 'target_ids is required' }.to_s) if target_ids.empty?

  target_ids.each { |target_id| mute_user(target_id: target_id) }
  { mutes: $user_mutes, duration: '7.11ms' }.to_s
end

# Unmute users (v2)
post '/api/v2/moderation/unmute' do
  target_ids = JSON.parse(request.body.read)['target_ids'] || []
  halt(400, { message: 'target_ids is required' }.to_s) if target_ids.empty?

  target_ids.each { |target_id| unmute_user(target_id: target_id) }
  { duration: '7.11ms' }.to_s
end

# Block user (v2)
post '/api/v2/users/block' do
  block_user(blocked_user_id: JSON.parse(request.body.read)['blocked_user_id'])
end

# Unblock user (v2)
post '/api/v2/users/unblock' do
  unblock_user(blocked_user_id: JSON.parse(request.body.read)['blocked_user_id'])
end

# Show blocked users (v2)
get '/api/v2/users/block' do
  { blocks: $blocked_users, duration: '7.11ms' }.to_s
end

# Create a guest user. v1 flattens the user extra data onto `user`; v2 nests it under `custom`.
['/guest', '/api/v2/guest'].each do |guest|
  post guest do
    body = request.body.read
    json = body.empty? ? {} : JSON.parse(body)
    create_guest_user(request_user: json['user'] || {}, nested_custom: guest.start_with?('/api/v2'))
  end
end

# Query message reminders
['/reminders/query', '/api/v2/chat/reminders/query'].each do |reminders_query|
  post reminders_query do
    { reminders: $reminders, duration: '7.11ms' }.to_s
  end
end

['/messages/:message_id/reminders', '/api/v2/chat/messages/:message_id/reminders'].each do |reminders|
  # Create message reminder
  post reminders do
    create_reminder(message_id: params[:message_id], remind_at: JSON.parse(request.body.read)['remind_at'])
  end

  # Update message reminder
  patch reminders do
    update_reminder(message_id: params[:message_id], remind_at: JSON.parse(request.body.read)['remind_at'])
  end

  # Delete message reminder
  delete reminders do
    delete_reminder(message_id: params[:message_id])
  end
end

# Scheduled messages are created through the send message routes, with `scheduled_at`.
['/scheduled_messages', '/api/v2/chat/scheduled_messages'].each do |scheduled_messages|
  # Query scheduled messages
  post "#{scheduled_messages}/query" do
    query_scheduled_messages(request_body: request.body.read)
  end

  # Update scheduled message
  patch "#{scheduled_messages}/:id" do
    update_scheduled_message(id: params[:id], request_body: request.body.read)
  end

  # Delete scheduled message
  delete "#{scheduled_messages}/:id" do
    delete_scheduled_message(id: params[:id])
  end

  # Send scheduled message now
  post "#{scheduled_messages}/:id/send_now" do
    send_scheduled_message_now(id: params[:id])
  end
end

# iOS sends every poll path under /api/v2, Flutter sends it unprefixed and Android is moving
# from unprefixed to /api/v2, so each poll route is registered under both spellings, like the
# v2 upload routes above.
['/polls', '/api/v2/polls'].each do |polls|
  # Create poll
  post polls do
    create_poll(request_body: request.body.read)
  end

  # Update poll
  put polls do
    update_poll(request_body: request.body.read)
  end

  # Query polls
  post "#{polls}/query" do
    { polls: $polls, duration: '7.11ms' }.to_s
  end

  # Get poll
  get "#{polls}/:poll_id" do
    poll = find_poll(params[:poll_id])
    halt(400, { message: "poll #{params[:poll_id]} not found" }.to_s) unless poll

    { poll: poll, duration: '7.11ms' }.to_s
  end

  # Partially update poll
  patch "#{polls}/:poll_id" do
    partial_update_poll(poll_id: params[:poll_id], request_body: request.body.read)
  end

  # Delete poll
  delete "#{polls}/:poll_id" do
    delete_poll(poll_id: params[:poll_id])
  end

  # Create poll option
  post "#{polls}/:poll_id/options" do
    create_poll_option(poll_id: params[:poll_id], request_body: request.body.read)
  end

  # Update poll option
  put "#{polls}/:poll_id/options" do
    update_poll_option(poll_id: params[:poll_id], request_body: request.body.read)
  end

  # Get poll option
  get "#{polls}/:poll_id/options/:option_id" do
    get_poll_option(poll_id: params[:poll_id], option_id: params[:option_id])
  end

  # Delete poll option
  delete "#{polls}/:poll_id/options/:option_id" do
    delete_poll_option(poll_id: params[:poll_id], option_id: params[:option_id])
  end

  # Query poll votes
  post "#{polls}/:poll_id/votes" do
    query_poll_votes(poll_id: params[:poll_id], request_body: request.body.read)
  end
end

['/messages', '/api/v2/chat/messages'].each do |messages|
  # Show thread list
  get "#{messages}/:message_id/replies" do
    paginate_thread_list(params: params)
  end

  # Cast poll vote or answer
  post "#{messages}/:message_id/polls/:poll_id/vote" do
    json = JSON.parse(request.body.read)
    cast_poll_vote(
      message_id: params[:message_id],
      poll_id: params[:poll_id],
      vote_data: json['vote'] || {}
    )
  end

  # Remove poll vote
  delete "#{messages}/:message_id/polls/:poll_id/vote/:vote_id" do
    remove_poll_vote(
      message_id: params[:message_id],
      poll_id: params[:poll_id],
      vote_id: params[:vote_id]
    )
  end
end

# Get link preview details
get '/og' do
  create_link_preview(params[:url])
end

get '/api/v2/og' do
  attachment = link_preview_attachment(params[:url])
  halt(400, { message: "No link preview mock for #{params[:url]}" }.to_json) if attachment.nil?

  # `custom` is required on the v2 OG response. The v2 fixtures already carry it;
  # the default only covers a v2 request served from the v1 fixtures.
  { 'custom' => {} }.merge(attachment).merge('duration' => '7.11ms').to_json
end

# App settings. The JS client loads them before every upload to check the upload configs, and
# fails the upload when they can't be loaded. No upload restrictions, like a default app. The generated
# client models require every field sent here, so keep the empty ones.
['/app', '/api/v2/app'].each do |app_path|
  get app_path do
    upload_config = {
      size_limit: 0,
      allowed_file_extensions: [],
      allowed_mime_types: [],
      blocked_file_extensions: [],
      blocked_mime_types: []
    }
    {
      app: {
        id: 1,
        name: 'stream-chat-test-mock-server',
        placement: '',
        async_url_enrich_enabled: false,
        auto_translation_enabled: false,
        file_upload_config: upload_config,
        image_upload_config: upload_config,
        defaults: {
          query_channels: { limit: 10, max_limit: 30, message_limit: 25, member_limit: 100 },
          get_or_create_channel: { messages: { limit: 100 }, members: { limit: 100 } }
        }
      },
      duration: '0.01ms'
    }.to_json
  end
end

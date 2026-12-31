class MessageType
  def self.regular
    :regular
  end

  def self.reply
    :reply
  end

  def self.ephemeral
    :ephemeral
  end

  def self.system
    :system
  end

  def self.error
    :error
  end
end

class MessageEventType
  def self.new
    'message.new'
  end

  def self.updated
    'message.updated'
  end

  def self.deleted
    'message.deleted'
  end
end

class DraftEventType
  def self.updated
    'draft.updated'
  end

  def self.deleted
    'draft.deleted'
  end
end

class SystemMessage
  def self.invalid_command(cmd)
    "Sorry, command #{cmd} doesn't exist. Try posting your message without the starting /"
  end

  def self.moderation
    'Message was blocked by moderation policies'
  end
end

class AttachmentActionType
  def self.send
    'send'
  end

  def self.cancel
    'cancel'
  end

  def self.shuffle
    'shuffle'
  end
end

# The real backend broadcasts message.new only for regular, reply and system
# messages. An ephemeral message (the giphy preview) is visible to its sender
# only and gets no event: it reaches the sender in the send response instead.
# Broadcasting one lets the event arrive after the sender cancelled the preview
# and bring the cancelled message back.
def broadcast_new_message?(message_type)
  [MessageType.regular, MessageType.reply, MessageType.system].include?(message_type)
end

def send_message_ws(response:, event_type:, hard_delete: false)
  ws_response = Mocks.message_ws
  ws_response['message_id'] = response['message']['id']
  ws_response['message'] = response['message']
  ws_response['user'] = response['message']['user']
  ws_response['cid'] = response['message']['cid']
  ws_response['channel_id'] = response['message']['cid'].split(':').last
  ws_response['created_at'] = response['message']['created_at']
  ws_response['type'] = event_type
  ws_response['hard_delete'] = hard_delete if event_type == MessageEventType.deleted
  ws_response.merge!(unread_counts) if event_type == MessageEventType.new
  broadcast_event(ws_response)
end

def find_message_by_id(id)
  $message_list.detect { |msg| msg['id'] == id }
end

def message_with_channel(message)
  return message if message.nil?

  channel = $channel_list['channels'].detect { |c| c['channel']['cid'] == message['cid'] }&.dig('channel')
  channel ||= begin
    type, id = message['cid'].to_s.split(':', 2)
    Mocks.channels['channels'].first['channel'].merge('cid' => message['cid'], 'id' => id, 'type' => type)
  end
  message.merge('channel' => channel)
end

# The search payload carries the term either as a plain string or wrapped in an
# operator condition like {"$autocomplete": "term"} or {"$q": "term"}. The channel
# scope arrives in filter_conditions as a bare cid or an operator hash like
# {"$in": ["messaging:<id>"]}; when present, only those channels are searched.
def search_messages(payload)
  condition = payload.dig('message_filter_conditions', 'text')
  term = condition.kind_of?(Hash) ? condition.values.first.to_s : condition.to_s
  cid_condition = payload.dig('filter_conditions', 'cid')
  cids = cid_condition.kind_of?(Hash) ? Array(cid_condition.values.first) : Array(cid_condition)
  pinned_condition = payload.dig('message_filter_conditions', 'pinned')
  pinned = pinned_condition.kind_of?(Hash) ? pinned_condition.values.first : pinned_condition
  $message_list.select do |msg|
    msg['type'] != 'deleted' &&
      (cids.empty? || cids.include?(msg['cid'])) &&
      (pinned.nil? || msg['pinned'] == pinned) &&
      msg['text'].to_s.downcase.include?(term.downcase)
  end
end

# Mirrors the backend response for a message sent with an id that already exists:
# HTTP 400 with the input error code 4. Clients rely on the code and the
# "already exists" text to recognize that the message was in fact delivered.
def duplicate_message_error(message_id)
  {
    code: 4,
    message: "SendMessage failed with error: \"a message with ID #{message_id} already exists\"",
    StatusCode: 400,
    duration: '0.10ms',
    more_info: 'https://getstream.io/chat/docs/api_errors_response',
    details: []
  }.to_json
end

def rejected_message_error
  {
    code: 4,
    message: 'SendMessage failed with error: "the message was rejected"',
    StatusCode: 400,
    duration: '0.10ms',
    more_info: 'https://getstream.io/chat/docs/api_errors_response',
    details: []
  }.to_json
end

def update_message(request_body:, params:, delete: false)
  timestamp = unique_date
  json = request_body.empty? ? {} : JSON.parse(request_body)
  ws_event_type = delete ? MessageEventType.deleted : MessageEventType.updated
  message = find_message_by_id(params[:message_id])

  if json['message']
    update_collection_refs(message, json['message']['collection_refs'])
    message['text'] = json['message']['text']
    message['html'] = json['message']['text'].to_html
    message['message_text_updated_at'] = timestamp
  elsif json['set'] && json['set']['text']
    message['text'] = json['set']['text']
    message['html'] = json['set']['text'].to_html
    message['message_text_updated_at'] = timestamp
  elsif json['set'] && json['set'].key?('pinned')
    message['pinned'] = json['set']['pinned']
    message['pinned_by'] = json['set']['pinned'] ? current_user : nil
    message['pinned_at'] = json['set']['pinned'] ? timestamp : nil
  elsif delete
    message['type'] = 'deleted'
    message['deleted_at'] = timestamp
    message['message_text_updated_at'] = nil
  end

  message['updated_at'] = timestamp
  response = Mocks.message
  response['message'] = message
  hard_delete = delete && %w[1 true].include?(params[:hard].to_s)
  $message_list.delete_if { |msg| msg['id'] == params[:message_id] } if hard_delete

  send_message_ws(response: response, event_type: ws_event_type, hard_delete: hard_delete)
  response.to_s
end

def create_message(request_body:, channel_id: nil)
  if $fail_messages
    halt(400, rejected_message_error)
  elsif $freeze_messages
    status(408)
    return nil
  elsif $delay_messages.to_i > 0
    sleep($delay_messages)
  end

  json = JSON.parse(request_body)
  message = json['message']

  # A future `scheduled_at` stores the message to send later. A past one sends it now.
  if json['scheduled_at']
    scheduled_response = schedule_message(json: json, channel_id: channel_id)
    return scheduled_response if scheduled_response
  end

  # The real backend enforces message id uniqueness and rejects a duplicate send
  # with a 400 input error (code 4). Mirror it so that a client retrying a message
  # whose response was lost gets the same behavior as in production, and so that
  # channel query responses can never contain the same message id twice.
  halt(400, duplicate_message_error(message['id'])) if message['id'] && find_message_by_id(message['id'])

  check_collection_refs(message['collection_refs'].to_a)
  post_message(message: message, channel_id: channel_id, skip_enrich_url: json['skip_enrich_url']).to_s
end

# Adds a message to the channel and emits `message.new`, as the backend does once a send
# request passes its checks. Returns the send message response.
def post_message(message:, channel_id:, skip_enrich_url: nil)
  parent_id = message['parent_id']
  quoted_message_id = message['quoted_message_id']
  channel_reply = message['show_in_channel']

  message_text = message['text'].to_s
  is_giphy = message_text.start_with?('/giphy')
  is_spam = !($forbidden_words & message_text.split).empty?
  is_invalid_command = !is_giphy && message_text.start_with?('/')
  message_text = SystemMessage.moderation if is_spam
  message_text = SystemMessage.invalid_command(message_text.sub('/', '')) if is_invalid_command

  message_type =
    if is_giphy
      MessageType.ephemeral
    elsif is_invalid_command || is_spam
      MessageType.error
    elsif channel_reply || parent_id.nil?
      MessageType.regular
    else
      MessageType.reply
    end

  # A thread reply clears the mark too, also when it isn't shown in the channel. This goes before
  # `mock_message`, which sends the update of the parent message.
  clear_app_user_soft_unread(channel_id) if [MessageType.regular, MessageType.reply].include?(message_type)

  timestamp = unique_date
  response = is_giphy ? Mocks.giphy : Mocks.message
  template_message = response['message']
  attachments = is_giphy ? template_message['attachments'] : message['attachments'] || template_message['attachments']
  set_collection_refs(template_message, message['collection_refs'])

  mocked_message = mock_message(
    template_message,
    message_type: message_type,
    channel_id: channel_id,
    message_id: message['id'],
    parent_id: parent_id,
    quoted_message_id: quoted_message_id,
    show_in_channel: channel_reply,
    text: message_text,
    user: $app_user ? current_user : template_message['user'],
    created_at: timestamp,
    updated_at: timestamp,
    attachments: attachments,
    skip_enrich_url: skip_enrich_url,
    command: is_invalid_command ? message['text'].to_s.sub('/', '') : nil,
    track_message: message_type != :error
  )

  # The poll message arrives with the poll id flattened onto the message root
  # (`poll_id`), never as a nested poll object: the client creates the poll with
  # POST /polls first and then sends a regular message referencing it.
  poll = message['poll_id'] ? find_poll(message['poll_id']) : nil
  if poll
    mocked_message['poll'] = poll
    # The backend's message carries the id too; stream-chat-js v10 keys the poll UI on it.
    mocked_message['poll_id'] = poll['id']
  end

  response['message'] = mocked_message
  if message_type == :regular
    track_message_read_states(channel_id: channel_id, message: mocked_message)
    update_last_message_at(channel_id: channel_id, message: mocked_message)
  end
  send_message_ws(response: response, event_type: MessageEventType.new) if broadcast_new_message?(message_type)
  response
end

def create_giphy(request_body:, message_id:)
  json = JSON.parse(request_body)
  message = find_message_by_id(message_id)
  action = json['form_data']['image_action']

  if action == AttachmentActionType.send
    message['attachments'][0]['actions'] = nil
    message['type'] = 'regular'
    message['command'] = 'giphy'
    message['text'] = ''
    message['html'] = ''
    channel_id = message['cid'].split(':').last
    # The preview didn't clear the mark: only the message that everyone sees does.
    clear_app_user_soft_unread(channel_id)
    update_last_message_at(channel_id: channel_id, message: message)
  elsif action == AttachmentActionType.shuffle
    # The backend answers with the ephemeral message, holding the next gif, and sends no event.
    # A response without a message reads as a cancelled preview in stream-chat-js v10.
    return { message: message, duration: '7.11ms' }.to_s
  elsif action == AttachmentActionType.cancel
    # The backend drops the ephemeral message and answers without one.
    $message_list.delete_if { |msg| msg['id'] == message_id }
    return { duration: '7.11ms' }.to_s
  else
    halt(503, 'Bad request')
    return
  end

  response = Mocks.message
  response['message'] = message
  send_message_ws(response: response, event_type: MessageEventType.new)
  response.to_s
end

def create_draft(channel_id:, request_body:)
  json = JSON.parse(request_body)
  text = json['message']['text']
  parent_id = json['message']['parent_id']
  message_id = json['message']['id']
  cid = "messaging:#{channel_id}"
  channel = find_channel_by_id(channel_id)
  parent_message = parent_id ? find_message_by_id(parent_id) : nil

  response = Mocks.draft
  response['draft']['created_at'] = unique_date
  response['draft']['message']['text'] = text
  response['draft']['message']['id'] = message_id
  response['draft']['channel_cid'] = cid
  response['draft']['channel'] = channel['channel']
  if parent_id
    response['draft']['parent_id'] = parent_id
    response['draft']['parent_message'] = parent_message
    response['draft']['message']['parent_id'] = parent_id
  end

  ws_response = Mocks.ws_draft_updated
  ws_response['type'] = DraftEventType.updated
  ws_response['cid'] = cid
  ws_response['created_at'] = response['draft']['created_at']
  ws_response['draft']['created_at'] = response['draft']['created_at']
  ws_response['draft']['channel_cid'] = ws_response['cid']
  ws_response['draft']['channel'] = channel['channel']
  ws_response['draft']['message']['text'] = text
  ws_response['draft']['message']['id'] = message_id

  # Create draft copy without channel and parent_message to avoid circular reference
  draft_copy = response['draft'].dup
  draft_copy.delete('channel')
  if parent_id
    draft_copy.delete('parent_message')
    ws_response['draft']['parent_id'] = parent_id
    ws_response['draft']['parent_message'] = parent_message
    ws_response['draft']['message']['parent_id'] = parent_id
    parent_message['draft'] = draft_copy
  else
    channel['draft'] = draft_copy
  end

  broadcast_event(ws_response)
  response.to_s
end

def delete_draft(channel_id:, params:)
  channel = find_channel_by_id(channel_id)
  ws_response = Mocks.ws_draft_deleted
  ws_response['type'] = DraftEventType.deleted
  ws_response['created_at'] = unique_date
  ws_response['cid'] = "messaging:#{channel_id}"
  ws_response['draft']['channel_cid'] = ws_response['cid']
  if params[:parent_id]
    parent_message = find_message_by_id(params[:parent_id])
    ws_response['draft']['parent_id'] = params[:parent_id]
    ws_response['draft']['parent_message'] = parent_message
    ws_response['draft']['parent_message']['draft'] = nil
    parent_message['draft'] = nil
  else
    channel['draft'] = nil
  end
  broadcast_event(ws_response)
  { duration: '7.11ms' }.to_s
end

def last_message_id
  last_message = $message_list.last
  last_message['id'] if last_message
end

def mock_message(
  message,
  message_id:,
  text:,
  user:,
  created_at:,
  updated_at:,
  deleted_at: nil,
  message_text_updated_at: nil,
  pinned: false,
  pinned_at: nil,
  pinned_by: nil,
  pin_expires: nil,
  message_type: :regular,
  channel_id: nil,
  command: nil,
  parent_id: nil,
  show_in_channel: nil,
  quoted_message_id: nil,
  attachments: nil,
  skip_enrich_url: nil,
  reply_count: 0,
  track_message: true
)
  if text
    text = text.to_s
    message['text'] = text
    message['html'] = text.to_html
  end

  if channel_id
    message['cid'] = "messaging:#{channel_id}"
    message['channel_id'] = channel_id
  end

  message['type'] = message_type
  message['pinned_at'] = pinned_at
  message['pinned_by'] = pinned_by
  message['pin_expires'] = pin_expires
  message['id'] = message_id if message_id
  message['command'] = command if command
  message['created_at'] = created_at if created_at
  message['updated_at'] = updated_at if updated_at
  message['deleted_at'] = deleted_at if deleted_at
  message['message_text_updated_at'] = message_text_updated_at if message_text_updated_at
  message['pinned'] = pinned
  message['attachments'] = attachments if attachments
  message['show_in_channel'] = show_in_channel if show_in_channel
  message['user'] = user if user
  message['reply_count'] = reply_count if reply_count

  if quoted_message_id
    message['quoted_message_id'] = quoted_message_id
    message['quoted_message'] = find_message_by_id(quoted_message_id)
  end

  if parent_id
    message['parent_id'] = parent_id
    parent_message = find_message_by_id(parent_id)
    parent_message['reply_count'] += 1
    parent_message['thread_participants'] ||= []
    parent_message['thread_participants'] << user unless parent_message['thread_participants'].include?(user)

    additional_response = Mocks.message_ws
    additional_response['cid'] = "messaging:#{channel_id}"
    additional_response['channel_id'] = channel_id
    additional_response['type'] = 'message.updated'
    additional_response['message'] = parent_message
    broadcast_event(additional_response)
  end

  if !skip_enrich_url && (text.include?('youtube.com/') || text.include?('unsplash.com/') || text.include?('giphy.com/'))
    json =
      if text.include?('youtube')
        Mocks.youtube_link
      elsif text.include?('unsplash')
        Mocks.unsplash_link
      else
        Mocks.giphy_link
      end
    link_attachments = json['message']['attachments']
    updated_attachments = (attachments || []) + (link_attachments || [])
    message['attachments'] = updated_attachments
  end

  $message_list << message if track_message && deleted_at.nil?
  message
end

def mock_attachments(params)
  attachments = []

  if params[:image]
    attachment = {}
    attachment['type'] = 'image'
    attachment['image_url'] = test_asset(attachment['type'])
    params[:image].to_i.times do |i|
      attachment['title'] = "#{attachment['type']}_#{i}"
      attachments << attachment
    end
  end

  if params[:file]
    attachment = {}
    attachment['type'] = 'file'
    attachment['file_size'] = 123_456
    attachment['mime_type'] = 'application/pdf'
    attachment['asset_url'] = test_asset(attachment['type'])
    params[:file].to_i.times do |i|
      attachment['title'] = "#{attachment['type']}_#{i}"
      attachments << attachment
    end
  end

  if params[:video]
    attachment = {}
    attachment['type'] = 'video'
    attachment['mime_type'] = 'video/mp4'
    attachment['asset_url'] = test_asset(attachment['type'])
    params[:video].to_i.times do |i|
      attachment['title'] = "#{attachment['type']}_#{i}"
      attachments << attachment
    end
  end

  params[:voice].to_i.times do |i|
    attachments << {
      'type' => 'voiceRecording',
      'title' => "voiceRecording_#{i}",
      'mime_type' => 'audio/aac',
      'file_size' => 13_199,
      'duration' => 3.0,
      'waveform_data' => Array.new(100) { |sample| (sample % 10) / 10.0 },
      # The recording is identified by its URL, so each one needs its own.
      'asset_url' => "#{test_asset('voiceRecording')}?recording=#{unique_id}"
    }
  end

  attachments.map! { |a| v2_attachment(a) } if $api_version == :v2
  attachments.empty? ? nil : attachments
end

# v2 carries non-standard attachment fields as custom data.
def v2_attachment(attachment)
  custom_keys = ['file_size', 'mime_type', 'duration', 'waveform_data']
  attachment.except(*custom_keys).merge('custom' => attachment.slice(*custom_keys))
end

def link_preview_attachment(url)
  return nil if url.nil?

  if url.include?('youtube')
    Mocks.youtube_link['message']['attachments'].first
  elsif url.include?('unsplash')
    Mocks.unsplash_link['message']['attachments'].first
  elsif url.include?('giphy')
    Mocks.giphy_link['message']['attachments'].first
  end
end

def create_link_preview(url)
  attachment = link_preview_attachment(url)
  return '' if attachment.nil?

  attachment.merge('duration' => '7.11ms').to_s
end

def paginate_message_list(params:, request_body:)
  channel = find_channel_by_id(params[:channel_id])
  json = request_body.empty? ? {} : JSON.parse(request_body)
  messages = json['messages']
  scheduled_messages = scheduled_messages_field(
    cid: "#{params[:channel_type]}:#{params[:channel_id]}",
    requested: json['include_scheduled_messages']
  )
  unless messages && messages['limit']
    channel['messages'] = channel_visible_messages(cid: channel['channel']['cid']) if channel
    return channel&.merge(scheduled_messages)&.merge('duration' => '7.11ms').to_s
  end

  message_list = channel_visible_messages(cid: "#{params[:channel_type]}:#{params[:channel_id]}")
  paginated_messages = mock_message_pagination(
    message_list: message_list,
    limit: messages['limit'].to_i,
    id_lt: messages['id_lt'],
    id_gt: messages['id_gt'],
    id_lte: messages['id_lte'],
    id_gte: messages['id_gte'],
    id_around: messages['id_around']
  )
  channel['messages'] = paginated_messages
  channel.merge(scheduled_messages).merge('duration' => '7.11ms').to_s
end

def paginate_thread_list(params:)
  thread_list = $message_list.select { |msg| msg['parent_id'] == params[:message_id] }
  # The backend's replies never include the parent; the native suites were written against this
  # mock's oldest page carrying it. stream-chat-js v10 (the run with ns timestamps) renders whatever
  # the page holds, so there it gets the backend's answer.
  parent_message = $ns_timestamps ? nil : find_message_by_id(params[:message_id])

  unless params[:limit] && parent_message
    thread_list.insert(0, parent_message) if parent_message
    return { messages: thread_list, duration: '7.11ms' }.to_s
  end

  thread_list.insert(0, parent_message) if parent_message

  paginated_messages = mock_message_pagination(
    message_list: thread_list,
    limit: params[:limit].to_i,
    id_lt: params[:id_lt],
    id_gt: params[:id_gt],
    id_lte: params[:id_lte],
    id_gte: params[:id_gte],
    id_around: params[:id_around]
  )

  { messages: paginated_messages, duration: '7.11ms' }.to_s
end

def mock_message_pagination(message_list:, limit:, id_lt: nil, id_gt: nil, id_lte: nil, id_gte: nil, id_around: nil)
  new_message_list = []
  start_with = nil
  end_with = nil

  if id_lt
    message_index = message_list.index { |msg| msg['id'] == id_lt }
    if message_index
      start_with = (message_index - limit) > 0 ? (message_index - limit) : 0
      end_with = (message_index - 1) > 0 ? (message_index - 1) : 0
    end
  elsif id_gt
    message_index = message_list.index { |msg| msg['id'] == id_gt }
    if message_index
      message_count = message_list.count - 1
      plus_limit = message_index + limit
      start_with = message_index
      end_with = plus_limit < message_count ? plus_limit : message_count
    end
  elsif id_lte
    message_index = message_list.index { |msg| msg['id'] == id_lte }
    if message_index
      minus_limit = message_index - limit
      start_with = minus_limit > 0 ? minus_limit : 0
      end_with = message_index
    end
  elsif id_gte
    message_index = message_list.index { |msg| msg['id'] == id_gte }
    if message_index
      message_count = message_list.count - 1
      plus_limit = message_index + limit
      start_with = message_index
      end_with = (plus_limit < message_count) ? (plus_limit - 1) : message_count
    end
  elsif id_around
    message_index = message_list.index { |msg| msg['id'] == id_around }
    if message_index && $centered_around_pagination
      start_with = [message_index - (limit / 2), 0].max
      end_with = [start_with + limit - 1, message_list.count - 1].min
    elsif message_index
      start_with = message_index
      end_with = [message_index + limit, message_list.count - 1].min
    end
  end

  if start_with && end_with
    end_with = [end_with, message_list.count - 1].min
    new_message_list = message_list[start_with..end_with] || []
  else
    new_message_list = message_list.last(limit) || []
  end

  new_message_list
end

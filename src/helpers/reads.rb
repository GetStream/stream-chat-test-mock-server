# Per-user read state, kept in each channel's `read` array with the same shape
# the backend serves: `user`, `last_read`, `unread_messages`, `last_read_message_id`.
# The channel query returns it as-is, so mutating these entries is all that is
# needed for the client to render unread counts and the unread separator.
#
# `soft_unread` is only there, and true, while the user has the channel marked unread
# without a message. `unread_messages` is 0 then: the backend never sends both.

def find_read_state(channel:, user_id:)
  channel['read'].detect { |read| read['user']['id'] == user_id }
end

def seed_read_state(channel:, user:, last_read:)
  read = {
    'user' => user,
    'last_read' => last_read,
    'unread_messages' => 0,
    'last_read_message_id' => nil
  }
  channel['read'] << read
  read
end

# Matches the backend's channel message predicate: (parent_id IS NULL) OR
# (show_in_channel = true). Thread replies sent also to the channel count as
# channel messages.
def channel_visible_messages(cid:)
  $message_list.select { |msg| msg['cid'] == cid && (msg['parent_id'].nil? || msg['show_in_channel']) }
end

# A new channel message is unread for every member except its author, whose
# read state advances to the message itself, like on the real backend. Either way the
# message clears a soft unread mark.
def track_message_read_states(channel_id:, message:)
  find_channel_by_id(channel_id)['read'].each do |read|
    clear_soft_unread(read)
    if read['user']['id'] == message['user']['id']
      read['last_read'] = message['created_at']
      read['last_read_message_id'] = message['id']
      read['unread_messages'] = 0
    else
      read['unread_messages'] += 1
    end
  end
end

# The app user's unread counts, as the backend sends them on the events that carry them.
# Like the backend, `unread_count` repeats the total. Clients require it on
# `notification.mark_read`: without it they fail to parse the event and reconnect.
# `grouped_unread_channels` has every seeded group plus `all`. A soft unread channel counts as
# an unread channel, and adds 1 to the total.
def unread_counts
  unread_channels = queried_channels(nil).select { |channel| current_user_unread?(channel) }
  total_unread_count = unread_channels.sum { |channel| [current_user_unread_messages(channel), 1].max }
  grouped = $channel_groups.to_h do |group|
    [group, unread_channels.count { |channel| channel_group(channel['channel']) == group }]
  end
  grouped[GROUPED_ALL_GROUP] = unread_channels.count
  {
    'unread_channels' => unread_channels.count,
    'unread_count' => total_unread_count,
    'total_unread_count' => total_unread_count,
    'grouped_unread_channels' => grouped
  }
end

def current_user_unread_messages(channel)
  find_read_state(channel: channel, user_id: current_user['id'])&.dig('unread_messages').to_i
end

def current_user_soft_unread?(channel)
  find_read_state(channel: channel, user_id: current_user['id'])&.dig('soft_unread') == true
end

def current_user_unread?(channel)
  current_user_unread_messages(channel) > 0 || current_user_soft_unread?(channel)
end

# Returns whether there was a mark to clear.
def clear_soft_unread(read)
  !read.delete('soft_unread').nil?
end

def mark_channel_read(channel:, user:)
  read = find_read_state(channel: channel, user_id: user['id']) ||
         seed_read_state(channel: channel, user: user, last_read: unique_date)
  clear_soft_unread(read)
  read['last_read'] = unique_date
  read['unread_messages'] = 0
  read['last_read_message_id'] = channel_visible_messages(cid: channel['channel']['cid']).last&.dig('id')
  read
end

# Advances the user's delivery state to the newest channel message without touching
# `last_read`. A user without a read entry gets one that predates every message, so
# the delivery does not count as a read.
def mark_channel_delivered(channel:, user:)
  last_message = channel_visible_messages(cid: channel['channel']['cid']).last
  return nil unless last_message

  read = find_read_state(channel: channel, user_id: user['id']) ||
         seed_read_state(channel: channel, user: user, last_read: channel['channel']['created_at'])
  read['last_delivered_at'] = unique_date
  read['last_delivered_message_id'] = last_message['id']
  read
end

# Rewinds the user's read state to just before `message_id`, so that message and
# everything after it count as unread, mirroring the backend's mark-unread.
def mark_channel_unread(channel:, user:, message_id:)
  messages = channel_visible_messages(cid: channel['channel']['cid'])
  message_index = messages.index { |msg| msg['id'] == message_id }
  return nil unless message_index

  first_unread_message = messages[message_index]
  read = find_read_state(channel: channel, user_id: user['id']) ||
         seed_read_state(channel: channel, user: user, last_read: unique_date)
  clear_soft_unread(read)
  # One tick of the date format's precision: a larger rewind could place last_read
  # before messages that precede the target when messages are microseconds apart.
  read['last_read'] = update_date(timestamp: first_unread_message['created_at'], minus_seconds: 0.000001)
  read['unread_messages'] = messages.count - message_index
  read['last_read_message_id'] = message_index.positive? ? messages[message_index - 1]['id'] : nil
  read
end

# Marks the whole channel unread without a message, which leaves the last read as it is.
# Like the backend, it does nothing for a channel that has unread messages or is already
# soft unread, and returns nil then.
def mark_channel_soft_unread(channel:, user:)
  read = find_read_state(channel: channel, user_id: user['id']) ||
         seed_read_state(channel: channel, user: user, last_read: unique_date)
  return nil if read['soft_unread'] || read['unread_messages'].to_i > 0

  read['soft_unread'] = true
  read
end

# The functions below change the app user's read state and send the events of that change.

def read_channel_as_app_user(channel)
  read = mark_channel_read(channel: channel, user: current_user)
  broadcast_event(
    'type' => 'notification.mark_read',
    'created_at' => unique_date,
    'cid' => channel['channel']['cid'],
    'channel_type' => 'messaging',
    'channel_id' => channel['channel']['id'],
    'channel' => channel['channel'],
    'user' => current_user,
    'last_read_message_id' => read['last_read_message_id'],
    'unread_messages' => 0,
    **unread_counts
  )
  # Like the backend, message.read names the last read message too.
  create_event(type: 'message.read', channel_id: channel['channel']['id'], last_read_message_id: read['last_read_message_id'])
end

def soft_unread_channel_as_app_user(channel)
  read = mark_channel_soft_unread(channel: channel, user: current_user)
  return unless read

  broadcast_event(
    'type' => 'notification.mark_unread',
    'created_at' => unique_date,
    'cid' => channel['channel']['cid'],
    'channel_type' => 'messaging',
    'channel_id' => channel['channel']['id'],
    'user' => current_user,
    'last_read_message_id' => read['last_read_message_id'],
    'last_read_at' => read['last_read'],
    'unread_messages' => 0,
    'soft_unread' => true,
    **unread_counts
  )
end

# Clears the app user's soft unread mark after their own message, thread reply or reaction, or a
# truncation. Like the backend, `notification.soft_unread_cleared` reports it only when there was
# a mark, and goes out before the event of the action that cleared it.
def clear_app_user_soft_unread(channel_id)
  read = find_read_state(channel: find_channel_by_id(channel_id), user_id: current_user['id'])
  return unless read && clear_soft_unread(read)

  broadcast_event(
    'type' => 'notification.soft_unread_cleared',
    'created_at' => unique_date,
    'cid' => "messaging:#{channel_id}",
    'channel_type' => 'messaging',
    'channel_id' => channel_id,
    'user' => current_user,
    **unread_counts
  )
end

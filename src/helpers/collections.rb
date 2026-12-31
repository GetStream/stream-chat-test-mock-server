# Collections are the shared objects a message points to with `collection_refs`. Each reference is `name:id`,
# and $collections maps it to its collection. A message holds the same objects under `collections`, so changing
# one in place shows in every later response and event. A deleted collection stays in the map as `notfound`.

# Creates the collection, or replaces the custom data of an existing one.
def save_collection(ref:, custom:)
  name, id = ref.split(':', 2)
  timestamp = unique_date
  collection = ($collections[ref] ||= {})
  collection.replace(
    'name' => name,
    'id' => id,
    'status' => 'ok',
    'created_at' => collection['created_at'] || timestamp,
    'updated_at' => timestamp,
    'custom' => custom
  )
end

def delete_collection(ref)
  check_collection_refs([ref])
  $collections[ref].replace($collections[ref].slice('name', 'id').merge('status' => 'notfound'))
end

# Rejects the request when a reference has no existing collection.
def check_collection_refs(refs)
  missing = refs.find { |ref| $collections.dig(ref, 'status') != 'ok' }
  halt(400, missing_collection_error(missing)) if missing
end

# Sets the references of a message: nil keeps the current ones and an empty list removes them.
def set_collection_refs(message, refs)
  return if refs.nil?

  if refs.empty?
    message.delete('collection_refs')
    message.delete('collections')
  else
    message['collection_refs'] = refs
    message['collections'] = $collections.slice(*refs)
  end
end

# Changes the references of a stored message. Like the backend, only the added ones have to exist.
def update_collection_refs(message, refs)
  check_collection_refs(refs.to_a - message['collection_refs'].to_a)
  set_collection_refs(message, refs)
end

def missing_collection_error(ref)
  {
    code: 4,
    message: "collection_refs: #{ref} is not an existing app collection",
    StatusCode: 400,
    duration: '0.10ms',
    more_info: 'https://getstream.io/chat/docs/api_errors_response',
    details: []
  }.to_json
end

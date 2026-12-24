TRANSCRIPT_ERRORS = %w[too_large unsupported_format unavailable].freeze

def voice_recordings(message)
  (message['attachments'] || []).select { |attachment| attachment['type'] == 'voiceRecording' }
end

def pending_recordings(message)
  voice_recordings(message).select { |recording| recording.dig('voice_transcript', 'status') == 'pending' }
end

# Marks the recordings without a transcript as pending. A repeated request changes nothing and sends no
# event. The transcripts arrive when a test calls /finish_transcription.
def transcribe_message(message_id:)
  message = find_message_by_id(message_id)
  halt(404, transcribe_error(code: 16, status: 404, message: "message with id #{message_id} doesn't exist")) unless message
  if $fail_transcriptions
    sleep($fail_transcriptions_delay) if $fail_transcriptions_delay.positive?
    halt(400, transcribe_error(code: 19, message: 'voice transcription is not enabled'))
  end

  recordings = voice_recordings(message)
  if recordings.empty? || !%w[regular reply].include?(message['type'].to_s)
    halt(400, transcribe_error(code: 4, message: 'message has no voice recording to transcribe'))
  end

  untranscribed = recordings.reject { |recording| recording['voice_transcript'] }
  if untranscribed.any?
    untranscribed.each { |recording| recording['voice_transcript'] = { 'status' => 'pending' } }
    send_transcript_update(message)
  end
  { message: message, duration: '7.11ms' }.to_s
end

def finish_transcription(message:, text:, error: nil)
  transcript =
    if error
      { 'status' => 'failed', 'error' => error }
    elsif text.empty?
      { 'status' => 'completed' }
    else
      { 'status' => 'completed', 'text' => text, 'languages' => [{ 'code' => 'en' }] }
    end
  pending_recordings(message).each { |recording| recording['voice_transcript'] = transcript }
  send_transcript_update(message)
end

def send_transcript_update(message)
  message['updated_at'] = unique_date
  send_message_ws(response: { 'message' => message }, event_type: MessageEventType.updated)
end

def transcribe_error(code:, message:, status: 400)
  {
    code: code,
    message: "TranscribeMessage failed with error: \"#{message}\"",
    StatusCode: status,
    duration: '0.10ms',
    more_info: 'https://getstream.io/chat/docs/api_errors_response',
    details: []
  }.to_json
end

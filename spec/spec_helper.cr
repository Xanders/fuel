require "spec"
require "../src/fuel"

class Fuel::Handler
  def polling?
    @mutex.synchronize { !@polls.empty? }
  end
end

def wait_for_poll(handler)
  deadline = Time.instant + 2.seconds
  until handler.polling?
    fail "poll did not start" if Time.instant >= deadline
    sleep 1.millisecond
  end
end

def event_headers(address, room, credential)
  headers = HTTP::Headers{"Authorization" => "Fuel #{credential.id}:#{credential.secret}"}
  issued = HTTP::Client.post("http://127.0.0.1:#{address.port}/fuel/v1/auth/event-token", headers, {session_id: room.id}.to_json)
  issued.status_code.should eq(200)
  token = JSON.parse(issued.body)["data"]["access_token"].as_s
  HTTP::Headers{"Authorization" => "Bearer #{token}"}
end

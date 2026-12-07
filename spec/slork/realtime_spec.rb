# frozen_string_literal: true

require "slork/realtime"

RSpec.describe Slork::Realtime do
  let(:client) { instance_double(Slork::SlackClient, connection_url: "wss://example.invalid/socket") }
  let(:events) { [] }
  let(:states) { [] }
  let(:realtime) do
    described_class.new(client: client, on_event: ->(e) { events << e }, on_state: ->(s) { states << s })
  end

  describe "#handle" do
    def handle(payload)
      realtime.send(:handle, JSON.generate(payload))
    end

    it "dispatches events from events_api envelopes with hash payloads" do
      event = { "type" => "message", "text" => "hi" }
      handle("type" => "events_api", "payload" => { "event" => event })
      expect(events).to eq([event])
    end

    it "dispatches events from JSON-string payloads" do
      event = { "type" => "message", "text" => "hi" }
      handle("type" => "events_api", "payload" => JSON.generate("event" => event))
      expect(events).to eq([event])
    end

    it "supports the legacy events envelope" do
      event = { "type" => "message" }
      handle("type" => "events", "payload" => { "event" => event })
      expect(events).to eq([event])
    end

    it "ignores hello frames" do
      handle("type" => "hello")
      expect(events).to be_empty
    end

    it "ignores envelopes without an event" do
      handle("type" => "events_api", "payload" => { "authorizations" => [] })
      expect(events).to be_empty
    end

    it "survives malformed JSON" do
      expect { realtime.send(:handle, "{not json") }.not_to raise_error
      expect(events).to be_empty
    end

    it "records retry_after and stops the reactor on disconnect" do
      allow(EventMachine).to receive(:reactor_running?).and_return(true)
      allow(EM).to receive(:stop)
      handle("type" => "disconnect", "reason" => "logout", "retry_after" => 3)
      expect(realtime.instance_variable_get(:@retry_after)).to eq(3.0)
      expect(EM).to have_received(:stop)
    end

    it "never lets callback errors escape" do
      strict = described_class.new(client: client, on_event: ->(_) { raise "boom" })
      expect { strict.send(:handle, JSON.generate("type" => "events_api", "payload" => { "event" => {} })) }
        .not_to raise_error
    end
  end

  describe "#supervise" do
    it "notifies connected/disconnected around a failed session and backs off" do
      sessions = 0
      allow(realtime).to receive(:session) do
        sessions += 1
        raise Slork::SlackClient::Error, "boom"
      end
      sleeps = []
      allow(realtime).to receive(:sleep) do |seconds|
        sleeps << seconds
        realtime.instance_variable_set(:@running, false)
      end

      realtime.instance_variable_set(:@running, true)
      realtime.send(:supervise)

      expect(sessions).to eq(1)
      expect(states).to eq([:connected, :disconnected])
      expect(sleeps).to eq([Slork::Realtime::RECONNECT_MIN])
    end

    it "honors retry_after from a disconnect frame" do
      allow(realtime).to receive(:session) do
        realtime.instance_variable_set(:@retry_after, 7.5)
      end
      sleeps = []
      allow(realtime).to receive(:sleep) do |seconds|
        sleeps << seconds
        realtime.instance_variable_set(:@running, false)
      end

      realtime.instance_variable_set(:@running, true)
      realtime.send(:supervise)

      expect(sleeps).to eq([7.5])
    end
  end
end
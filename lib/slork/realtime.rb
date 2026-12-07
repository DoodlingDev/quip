# frozen_string_literal: true

require "json"
require "eventmachine"
require "em-websocket"
require "faye/websocket"

module Slork
  # Socket Mode listener: keeps a WebSocket open (via an app-level token) and
  # delivers parsed event hashes to the on_event callback. Runs EventMachine
  # on a dedicated supervisor thread; reconnects with exponential backoff.
  class Realtime
    RECONNECT_MIN = 1.0
    RECONNECT_MAX = 30.0

    def initialize(client:, on_event:, on_state: nil)
      @client = client
      @on_event = on_event
      @on_state = on_state
      @running = false
      @retry_after = nil
      @thread = nil
    end

    def start
      return if @running

      @running = true
      @thread = Thread.new { supervise }
    end

    def stop
      return unless @running

      @running = false
      begin
        EM.stop if EventMachine.reactor_running?
      rescue StandardError
        nil
      end
      @thread&.join(1)
      begin
        @thread&.kill
      rescue ThreadError
        nil
      end
      @thread = nil
    end

    private

    def supervise
      backoff = RECONNECT_MIN
      while @running
        begin
          url = @client.connection_url
          notify_state(:connected)
          backoff = RECONNECT_MIN
          session(url)
        rescue StandardError
          nil
        end
        break unless @running

        notify_state(:disconnected)
        sleep(@retry_after || backoff)
        @retry_after = nil
        backoff = [backoff * 2, RECONNECT_MAX].min
      end
    end

    def session(url)
      EM.run do
        ws = Faye::WebSocket::Client.new(url)

        ws.on(:message) { |event| handle(event.data) }
        ws.on(:close) { EM.stop }
        ws.on(:error) { EM.stop }
      end
    end

    def handle(data)
      msg = JSON.parse(data)
      case msg["type"]
      when "hello"
        nil
      when "events_api", "events"
        dispatch(payload(msg["payload"]))
      when "disconnect"
        @retry_after = msg["retry_after"].to_f
        EM.stop
      end
    rescue StandardError
      nil
    end

    def payload(raw)
      return raw if raw.is_a?(Hash)
      return nil if raw.nil?

      JSON.parse(raw)
    rescue JSON::ParserError
      nil
    end

    def dispatch(payload)
      event = payload.is_a?(Hash) ? payload["event"] : nil
      return if event.nil?

      @on_event.call(event)
    rescue StandardError
      nil
    end

    def notify_state(state)
      @on_state&.call(state)
    rescue StandardError
      nil
    end
  end
end
# frozen_string_literal: true

require "slack-ruby-client"

Hashie.logger = Logger.new(IO::NULL)

module Quip
  class SlackClient
    class Error < StandardError; end
    class RateLimitError < Error; end

    CONVERSATION_TYPES = "public_channel,private_channel,im,mpim"

    def self.default
      token = ENV["SLACK_USER_TOKEN"]
      raise Error, "SLACK_USER_TOKEN is not set — copy .env.example to .env and fill it in" if token.nil? || token.empty?

      new(token: token)
    end

    def initialize(token:)
      @client = Slack::Web::Client.new(token: token)
    end

    def whoami
      api(:auth_test)
    end

    def connection_url
      api(:apps_connections_open)["url"]
    end

    def channels
      paginate(:conversations_list, key: "channels", types: CONVERSATION_TYPES, limit: 1000)
    end

    def users
      paginate(:users_list, key: "members", limit: 1000)
    end

    # Custom workspace emoji, keyed by shortcode. Empty when the workspace
    # has none or the token lacks the emoji:read scope (raises in that case).
    def emoji_list
      api(:emoji_list)["emoji"] || {}
    end

    def history(channel:, limit: 50)
      api(:conversations_history, channel: channel, limit: limit)["messages"]
    end

    def replies(channel:, ts:, limit: 1000)
      api(:conversations_replies, channel: channel, ts: ts, limit: limit)["messages"]
    end

    def post(channel:, text:, thread_ts: nil)
      params = { channel: channel, text: text }
      params[:thread_ts] = thread_ts if thread_ts
      api(:chat_postMessage, **params)
    end

    private

    attr_reader :client

    def api(method, **params)
      stringify(client.public_send(method, **params))
    rescue Slack::Web::Api::Errors::TooManyRequestsError
      raise RateLimitError, "rate limited by Slack (429) — try again shortly"
    end

    def paginate(method, key:, **params)
      results = []
      cursor = nil
      loop do
        body = api(method, **(cursor ? params.merge(cursor: cursor) : params))
        results.concat(body[key])
        cursor = body.dig("response_metadata", "next_cursor")
        break if cursor.nil? || cursor.empty?
      end
      results
    end

    def stringify(value)
      case value
      when Hash then value.each_with_object({}) { |(k, v), h| h[k.to_s] = stringify(v) }
      when Array then value.map { |v| stringify(v) }
      else value
      end
    end
  end
end
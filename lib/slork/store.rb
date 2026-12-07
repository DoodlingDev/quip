# frozen_string_literal: true

module Slork
  class Store
    Channel = Struct.new(:id, :kind, :label, keyword_init: true)

    KIND_ORDER = { "dm" => 0, "mpim" => 1, "private" => 2, "public" => 3, "other" => 9 }.freeze
    MESSAGE_SUBTYPES = %w[bot_message me_message thread_broadcast].freeze

    def initialize(client)
      @client = client
      @users = {}
      @channels = []
      @history = {}
      @mutex = Mutex.new
    end

    attr_reader :users, :channels

    def load!
      load_users
      load_channels
      self
    end

    def load_users
      @users = @client.users.to_h { |u| [u["id"], display_name(u)] }
    end

    def user_name(id)
      @users[id] || id
    end

    def load_channels
      @channels = @client.channels.filter_map do |convo|
        next if convo["is_archived"]

        build_channel(convo)
      end.sort_by { |c| [KIND_ORDER.fetch(c.kind, 9), c.label.downcase] }
    end

    def filter(query)
      q = query.to_s.strip.downcase
      return channels if q.empty?

      channels.select { |c| c.label.downcase.include?(q) }
    end

    def cached?(channel_id)
      @mutex.synchronize { @history.key?(channel_id) }
    end

    def history(channel_id)
      cached = @mutex.synchronize { @history[channel_id] }
      return cached if cached

      msgs = load_history(channel_id)
      @mutex.synchronize { @history[channel_id] ||= msgs }
      msgs
    end

    def refresh(channel_id)
      uncache(channel_id)
      history(channel_id)
    end

    def uncache(channel_id)
      @mutex.synchronize { @history.delete(channel_id) }
    end

    # Ingest a raw Socket Mode message event. Returns true when a cached
    # history was updated.
    def ingest_event(event)
      return false unless event.is_a?(Hash)
      return false unless event["type"] == "message"
      return false if event["subtype"] && !MESSAGE_SUBTYPES.include?(event["subtype"])

      channel_id = event["channel"]
      ts = event["ts"].to_f
      return false if channel_id.nil? || ts.zero?

      normalized = normalize(event)
      @mutex.synchronize do
        list = @history[channel_id]
        next false unless list
        next false if list.any? { |m| m[:ts].to_f == ts }

        index = list.find_index { |m| m[:ts].to_f > ts } || list.length
        list.insert(index, normalized)
        true
      end
    end

    private

    def build_channel(convo)
      Channel.new(id: convo["id"], kind: kind(convo), label: label(convo))
    end

    def kind(convo)
      case convo["id"]
      when /\AD/ then "dm"
      when /\AG/ then "mpim"
      when /\AC/ then convo["is_private"] ? "private" : "public"
      else "other"
      end
    end

    def label(convo)
      return convo["name"] if !convo["name"].to_s.empty?
      return user_name(convo["user"]) if convo["id"].to_s.start_with?("D") && convo["user"]

      convo["id"].to_s
    end

    def display_name(user)
      name = user.dig("profile", "display_name").to_s
      return name unless name.empty?

      user["real_name"].to_s.then { |s| s.empty? ? (user["name"] || user["id"]) : s }
    end

    def load_history(channel_id)
      @client.history(channel: channel_id).reverse.map { |m| normalize(m) }
    end

    def normalize(msg)
      {
        ts: msg["ts"],
        user: msg["user"],
        author: author(msg),
        text: render_text(msg["text"].to_s),
        subtype: msg["subtype"],
      }
    end

    def author(msg)
      return user_name(msg["user"]) if msg["user"]

      msg["username"] || "slack"
    end

    def render_text(text)
      text
        .gsub(/<@(U[A-Z0-9]+)(?:\|[^>]*)?>/) { "@#{user_name(Regexp.last_match(1))}" }
        .gsub(/<!(here|channel)\|[^>]*>/i, "@\1")
        .gsub(/<([^|>]+)\|([^>]+)>/, '\2')
        .gsub(%r{<(https?://[^>|]+)(?:\|[^>]*)?>}) { Regexp.last_match(1) }
        .gsub("&amp;", "&")
        .gsub("&lt;", "<")
        .gsub("&gt;", ">")
        .gsub("&quot;", '"')
        .gsub("&#39;", "'")
    end
  end
end
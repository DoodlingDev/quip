# frozen_string_literal: true

module Quip
  class Store
    Channel = Struct.new(:id, :kind, :label, keyword_init: true)

    KIND_ORDER = { "dm" => 0, "mpim" => 1, "private" => 2, "public" => 3, "other" => 9 }.freeze
    MESSAGE_SUBTYPES = %w[bot_message me_message thread_broadcast].freeze
    LINK_RE = %r{<(https?://[^|>]+)(?:\|([^>]+))?>}
    BARE_URL_RE = %r{https?://[^\s<>]+}
    MENTION_RE = %r{<@(U[A-Z0-9]+)(?:\|[^>]*)?>}
    CODE_RE = /```([\s\S]*?)```|`([^`\n]+?)`/
    CODE_START = "\uE000"
    CODE_END = "\uE001"

    def initialize(client)
      @client = client
      @users = {}
      @channels = []
      @channel_by_id = {}
      @emoji_names = []
      @emoji_error = nil
      @history = {}
      @threads = {}
      @unread = {}
      @mutex = Mutex.new
    end

    attr_reader :users, :channels, :channel_by_id, :emoji_names, :emoji_error

    def load!
      load_users
      load_channels
      load_emoji
      self
    end

    # Custom workspace emoji plus the built-in Unicode set, straight from
    # the server so the list never drifts. On failure the menu is empty and
    # emoji_error explains why (e.g. a missing emoji:read scope).
    def load_emoji
      catalog = @client.emoji_list
      @emoji_names = (catalog[:custom] + catalog[:builtins]).uniq
      @emoji_error = nil
      @emoji_names
    rescue StandardError => e
      @emoji_names = []
      @emoji_error = e.message
      @emoji_names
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
      @channel_by_id = @channels.to_h { |c| [c.id, c] }
      @channels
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

    def latest_ts(channel_id)
      list = @mutex.synchronize { @history[channel_id] }
      msg = list&.last
      msg && msg[:ts].to_f
    end

    def peek_latest_ts(channel_id)
      msg = @client.history(channel: channel_id, limit: 1).first
      msg && msg["ts"].to_f
    end

    def mark_unread(channel_id, ts)
      @mutex.synchronize do
        current = @unread[channel_id]
        @unread[channel_id] = ts if current.nil? || ts > current
      end
    end

    def mark_read(channel_id)
      @mutex.synchronize { @unread.delete(channel_id) }
    end

    def unread?(channel_id)
      @mutex.synchronize { @unread.key?(channel_id) }
    end

    def unread_since(channel_id)
      @mutex.synchronize { @unread[channel_id] }
    end

    # A thread's messages (parent + replies), oldest first.
    def thread(channel_id, ts)
      key = [channel_id, ts]
      cached = @mutex.synchronize { @threads[key] }
      return cached if cached

      msgs = @client.replies(channel: channel_id, ts: ts).map { |m| normalize(m) }
      msgs = msgs.sort_by { |m| m[:ts].to_f }
      @mutex.synchronize { @threads[key] ||= msgs }
      msgs
    end

    def thread_cached?(channel_id, ts)
      @mutex.synchronize { @threads.key?([channel_id, ts]) }
    end

    def refresh_thread(channel_id, ts)
      uncache_thread(channel_id, ts)
      thread(channel_id, ts)
    end

    def uncache_thread(channel_id, ts)
      @mutex.synchronize { @threads.delete([channel_id, ts]) }
    end

    # Ingest a raw Socket Mode event. Returns true when a cached
    # history was updated.
    def ingest_event(event)
      return false unless event.is_a?(Hash)

      case event["type"]
      when "message" then ingest_message(event)
      when "reaction_added" then ingest_reaction(event, 1)
      when "reaction_removed" then ingest_reaction(event, -1)
      else false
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
        reactions: reactions(msg),
        thread_ts: msg["thread_ts"],
        reply_count: msg["reply_count"].to_i,
        links: extract_links(msg["text"].to_s),
        mentions: extract_mentions(msg["text"].to_s),
      }
    end

    def self.clean_url(u)
      c = u.sub(/[\s.,;:!?]+\z/, "")
      c = c.sub(/\)\z/, "") if c.count(")") > c.count("(")
      c
    end

    def reactions(msg)
      (msg["reactions"] || []).to_h { |r| [r["name"], r["count"]] }
    end

    def ingest_message(event)
      return false if event["subtype"] && !MESSAGE_SUBTYPES.include?(event["subtype"])

      channel_id = event["channel"]
      ts = event["ts"].to_f
      return false if channel_id.nil? || ts.zero?

      normalized = normalize(event)

      @mutex.synchronize do
        target =
          if thread_reply?(event)
            @threads[[channel_id, event["thread_ts"]]]
          else
            @history[channel_id]
          end
        next false unless target
        insert_sorted(target, normalized)
      end
    end

    def thread_reply?(event)
      thread_ts = event["thread_ts"]
      !thread_ts.nil? && thread_ts != event["ts"]
    end

    def insert_sorted(list, normalized)
      ts = normalized[:ts].to_f
      return false if list.any? { |m| m[:ts].to_f == ts }

      index = list.find_index { |m| m[:ts].to_f > ts } || list.length
      list.insert(index, normalized)
      true
    end

    def ingest_reaction(event, delta)
      item = event["item"]
      return false unless item.is_a?(Hash) && item["type"] == "message"

      channel_id = item["channel"]
      ts = item["ts"].to_f
      name = event["reaction"]
      return false if channel_id.nil? || ts.zero? || name.nil?

      @mutex.synchronize do
        list = @history[channel_id]
        next false unless list

        msg = list.find { |m| m[:ts].to_f == ts }
        next false unless msg

        updated = (msg[:reactions] || {}).dup
        count = (updated[name] || 0) + delta
        count > 0 ? updated[name] = count : updated.delete(name)
        msg[:reactions] = updated
        true
      end
    end

    def author(msg)
      return user_name(msg["user"]) if msg["user"]

      msg["username"] || "slack"
    end

    def extract_links(raw)
      plain = code_segments(raw).reject { |s| s[:code] }.map { |s| s[:text] }.join("\n")
      links = []
      plain.scan(LINK_RE) do |url, label|
        links << { url: url, label: label.to_s.empty? ? url : label }
      end
      plain.gsub(/<[^>]*>/, "").scan(BARE_URL_RE) do |u|
        clean = self.class.clean_url(u)
        links << { url: clean, label: clean } unless clean.empty? || links.any? { |l| l[:url] == clean }
      end
      links
    end

    def extract_mentions(raw)
      plain = code_segments(raw).reject { |s| s[:code] }.map { |s| s[:text] }.join("\n")
      seen = {}
      mentions = []
      plain.scan(MENTION_RE) do
        id = Regexp.last_match(1)
        next if seen[id]

        seen[id] = true
        mentions << { id: id, name: user_name(id) }
      end
      mentions
    end

    def code_segments(text)
      segments = []
      pos = 0
      while (m = CODE_RE.match(text, pos))
        segments << { text: text[pos...m.begin(0)], code: false }
        inner = m[1] || m[2]
        inner = inner.sub(/\A\n/, "").sub(/\n\z/, "") if m[1]
        segments << { text: inner, code: true }
        pos = m.end(0)
      end
      segments << { text: text[pos..].to_s, code: false }
      segments
    end

    def render_text(text)
      code_segments(text).map { |seg| seg[:code] ? "#{CODE_START}#{seg[:text]}#{CODE_END}" : render_plain(seg[:text]) }.join
    end

    def render_plain(text)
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
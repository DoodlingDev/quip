# frozen_string_literal: true

require "dotenv"
require "cli/ui"
require_relative "slack_client"
require_relative "store"
require_relative "config"
require_relative "realtime"
require_relative "ui"
require_relative "version"

Dotenv.load(File.expand_path("../../.env", __dir__))

module Slork
  class CLI
    def run(argv = ARGV)
      command, *args = argv
      case command
      when nil, "tui" then tui
      when "spike" then spike
      when "history" then history(args)
      when "send" then post_message(args)
      when "version", "--version", "-v" then puts "slork #{Slork::VERSION}"
      when "help", "--help", "-h" then help
      else
        warn "unknown command: #{command}"
        help
        exit 1
      end
    rescue SlackClient::Error, Slack::Web::Api::Error => e
      warn e.message
      exit 1
    end

    private

    def client
      @client ||= SlackClient.default
    end

    def spike
      me = client.whoami
      puts "logged in as #{me["user"]} in #{me["team"]}"
      users = user_names
      conversations = client.channels
      puts "#{conversations.size} conversations:"
      conversations.each do |convo|
        puts format("  %-12s %-9s %s", convo["id"], channel_kind(convo), channel_label(convo, users))
      end
    end

    def history(args)
      channel, = args
      abort "usage: slork history <channel-id>" if channel.nil?

      users = user_names
      messages = client.history(channel: channel).reverse
      if messages.empty?
        puts "no messages"
        return
      end

      messages.each do |msg|
        stamp = Time.at(msg["ts"].to_f).strftime("%Y-%m-%d %H:%M")
        author = msg["user"] ? (users[msg["user"]] || msg["user"]) : (msg["username"] || "slack")
        text = render_text(msg["text"], users)
        text = "[#{msg["subtype"]}]" if text.nil? || text.empty?
        puts format("%s  %-20s %s", stamp, author, text)
      end
    end

    def post_message(args)
      channel, text = args
      abort "usage: slork send <channel-id-or-name> <message>" if channel.nil? || text.nil?

      body = client.post(channel: channel, text: text)
      puts "posted to #{body["channel"]} (ts #{body["ts"]})"
    end

    def tui
      ::CLI::UI::StdoutRouter.enable

      ui = nil
      store = nil
      config = Config.load
      state = State.load
      ::CLI::UI::SpinGroup.new do |group|
        group.add("connecting to Slack") do
          me = client.whoami
          store = Store.new(client).load!
          ui = UI.new(client: client, store: store, me: me, config: config, state: state)
          ui.preload
        end
      end

      realtime = start_realtime(ui)
      ui.run
    ensure
      realtime&.stop
    end

    def start_realtime(ui)
      token = ENV["SLACK_APP_TOKEN"].to_s
      return nil if token.empty? || token.start_with?("xapp-your")

      Realtime.new(
        client: SlackClient.new(token: token),
        on_event: ->(event) { ui.handle_realtime_event(event) },
        on_state: ->(state) do
          ui.realtime_state = state
          ui.mark_dirty
        end
      ).tap(&:start)
    rescue StandardError => e
      warn "realtime disabled: #{e.message}"
      nil
    end

    def help
      puts <<~USAGE
        slork — Slack in your terminal, as you

        usage:
          slork                       open the TUI
          slork tui                   open the TUI
          slork spike                 show who you are and list conversations
          slork history <channel>     dump recent messages of a channel
          slork send <channel> <msg>  post a message as you
          slork version               show version
      USAGE
    end

    def user_names
      client.users.to_h { |u| [u["id"], display_name(u)] }
    end

    def display_name(user)
      user.dig("profile", "display_name") || user["real_name"] || user["name"] || user["id"]
    end

    def channel_kind(convo)
      case convo["id"]
      when /\AC/ then convo["is_private"] ? "private" : "public"
      when /\AG/ then "group-dm"
      when /\AD/ then "dm"
      else "?"
      end
    end

    def channel_label(convo, users)
      return convo["name"] if convo["name"]
      return "dm with #{users[convo["user"]] || convo["user"]}" if convo["id"].start_with?("D")

      convo["id"]
    end

    def render_text(text, users)
      return nil if text.nil?

      text
        .gsub(/<@(U[A-Z0-9]+)(?:\|[^>]*)?>/) { "@#{users[Regexp.last_match(1)] || Regexp.last_match(1)}" }
        .gsub(/<([^|>]+)\|([^>]+)>/, '\2')
    end
  end
end
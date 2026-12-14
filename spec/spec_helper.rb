# frozen_string_literal: true

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

require "logger"

# Minimal stand-in for Quip::SlackClient used by Store specs.
class FakeSlack
  attr_reader :history_calls, :posts, :history_data, :replies_calls, :replies_data

  def initialize(channels: [], users: [], history: {}, replies: {}, emoji: { custom: [], builtins: [] })
    @channels = channels
    @users = users
    @history_data = history
    @replies_data = replies
    @emoji_data = emoji
    @history_calls = []
    @replies_calls = []
    @posts = []
  end

  def users
    @users
  end

  def channels
    @channels
  end

  def emoji_list
    @emoji_data
  end

  def history(channel:, limit: nil)
    @history_calls << channel
    list = (@history_data[channel] || []).map { |m| m.merge("ok" => true) }.reverse
    limit ? list.first(limit) : list
  end

  def replies(channel:, ts:, limit: 1000)
    @replies_calls << { channel: channel, ts: ts }
    @replies_data["#{channel}:#{ts}"] || []
  end

  def post(channel:, text:, thread_ts: nil)
    @posts << { channel: channel, text: text, thread_ts: thread_ts }
    { "ok" => true, "channel" => channel, "ts" => "1.0" }
  end
end

module SpecHelpers
  def channel(id:, kind:, label:)
    { "id" => id, "is_archived" => false, "is_private" => kind == "private", "name" => label, "user" => nil }
  end

  def user(id:, name:, display: nil)
    { "id" => id, "name" => name, "real_name" => name, "profile" => { "display_name" => display } }
  end

  def message(ts:, user: nil, text: "", **extra)
    { "ts" => ts, "user" => user, "text" => text }.merge(extra.transform_keys(&:to_s))
  end
end

RSpec.configure do |config|
  config.include SpecHelpers
  config.expect_with(:rspec) { |e| e.syntax = :expect }
end
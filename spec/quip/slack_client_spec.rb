# frozen_string_literal: true

require "quip/slack_client"

RSpec.describe Quip::SlackClient do
  subject(:client) { described_class.new(token: "xoxp-test") }

  let(:web) { double("slack web") }

  before do
    allow(Slack::Web::Client).to receive(:new).and_return(web)
  end

  describe "#history" do
    it "returns string-keyed messages" do
      allow(web).to receive(:conversations_history)
        .with(channel: "C1", limit: 50)
        .and_return({ "ok" => true, "messages" => [{ "ts" => "1.0", "text" => "hi" }] })

      expect(client.history(channel: "C1")).to eq([{ "ts" => "1.0", "text" => "hi" }])
    end
  end

  describe "#replies" do
    it "fetches a thread's messages" do
      allow(web).to receive(:conversations_replies)
        .with(channel: "C1", ts: "1.0", limit: 1000)
        .and_return({ "ok" => true, "messages" => [{ "ts" => "1.0" }, { "ts" => "2.0" }] })

      expect(client.replies(channel: "C1", ts: "1.0").map { |m| m["ts"] }).to eq(%w[1.0 2.0])
    end
  end

  describe "#post" do
    it "posts a channel message without thread_ts" do
      allow(web).to receive(:chat_postMessage)
        .with(channel: "C1", text: "hi")
        .and_return({ "ok" => true })

      client.post(channel: "C1", text: "hi")
    end

    it "passes thread_ts for thread replies" do
      allow(web).to receive(:chat_postMessage)
        .with(channel: "C1", text: "hi", thread_ts: "1.0")
        .and_return({ "ok" => true })

      client.post(channel: "C1", text: "hi", thread_ts: "1.0")
    end
  end

  describe "error mapping" do
    it "converts 429s into RateLimitError" do
      response = double("response", headers: { "retry-after" => "30" })
      allow(web).to receive(:auth_test).and_raise(Slack::Web::Api::Errors::TooManyRequestsError.new(response))
      expect { client.whoami }.to raise_error(described_class::RateLimitError, /rate limited/)
    end

    it "lets other API errors propagate" do
      allow(web).to receive(:auth_test).and_raise(Slack::Web::Api::Errors::SlackError.new("not authed"))
      expect { client.whoami }.to raise_error(Slack::Web::Api::Errors::SlackError, "not authed")
    end
  end

  describe "#paginate" do
    it "follows cursors until exhausted" do
      allow(web).to receive(:conversations_list)
        .with(types: described_class::CONVERSATION_TYPES, limit: 1000)
        .and_return({ "channels" => [{ "id" => "C1" }], "response_metadata" => { "next_cursor" => "abc" } })
      allow(web).to receive(:conversations_list)
        .with(types: described_class::CONVERSATION_TYPES, limit: 1000, cursor: "abc")
        .and_return({ "channels" => [{ "id" => "C2" }], "response_metadata" => { "next_cursor" => "" } })

      expect(client.channels.map { |c| c["id"] }).to eq(%w[C1 C2])
    end
  end

  describe "#connection_url" do
    it "opens a Socket Mode connection with string keys" do
      allow(web).to receive(:apps_connections_open).and_return({ "ok" => true, "url" => "wss://x" })
      expect(client.connection_url).to eq("wss://x")
    end
  end

  describe "#emoji_list" do
    it "returns custom and built-in emoji names" do
      allow(web).to receive(:emoji_list)
        .with(include_categories: true)
        .and_return({ "ok" => true,
                      "emoji" => { "pirate-ralph" => "https://example.com/r.png" },
                      "categories" => [{ "emoji_names" => ["tada", "fire"], "name" => "Symbols" }] })
      expect(client.emoji_list).to eq(custom: ["pirate-ralph"], builtins: %w[tada fire])
    end

    it "returns empty sets when the response has no emoji or categories" do
      allow(web).to receive(:emoji_list).with(include_categories: true).and_return({ "ok" => true })
      expect(client.emoji_list).to eq(custom: [], builtins: [])
    end
  end

  describe ".default" do
    it "builds from SLACK_USER_TOKEN" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("SLACK_USER_TOKEN").and_return("xoxp-real")
      expect(described_class.default).to be_a(described_class)
    end

    it "raises when the token is missing" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("SLACK_USER_TOKEN").and_return(nil)
      expect { described_class.default }.to raise_error(described_class::Error, /SLACK_USER_TOKEN/)
    end
  end
end
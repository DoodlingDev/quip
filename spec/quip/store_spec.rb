# frozen_string_literal: true

require "quip/store"

RSpec.describe Quip::Store do
  let(:client) do
    FakeSlack.new(
      channels: [
        channel(id: "C9", kind: "public", label: "zebra"),
        channel(id: "C1", kind: "public", label: "apple"),
        channel(id: "D2", kind: "dm", label: "Bob"),
        channel(id: "G1", kind: "mpim", label: "team chat"),
        channel(id: "C2", kind: "private", label: "secret-plans"),
        { "id" => "C3", "is_archived" => true, "name" => "old-stuff" },
      ],
      users: [
        user(id: "U1", name: "alice", display: "Alice"),
        user(id: "U2", name: "bob"),
      ],
      history: {
        "C1" => [
          message(ts: "100.0", user: "U1", text: "first <@U2> see <https://example.com|example>"),
          message(ts: "200.0", user: "U2", text: "second"),
        ],
      }
    )
  end
  subject(:store) { described_class.new(client) }

  describe "#load!" do
    it "loads users and channels, skipping archived" do
      store.load!
      expect(store.users).to eq("U1" => "Alice", "U2" => "bob")
      expect(store.channels.map(&:id)).to eq(%w[D2 G1 C2 C1 C9])
    end

    it "sorts dm, mpim, private, public — each alphabetical" do
      store.load!
      expect(store.channels.map { |c| [c.kind, c.label] }).to eq(
        [["dm", "Bob"], ["mpim", "team chat"], ["private", "secret-plans"], ["public", "apple"], ["public", "zebra"]]
      )
    end

    it "labels unnamed DMs with the counterpart user name" do
      fake = FakeSlack.new(channels: [{ "id" => "D7", "is_archived" => false, "user" => "U1" }], users: [user(id: "U1", name: "alice", display: "Alice")])
      expect(described_class.new(fake).tap(&:load!).channels.first.label).to eq("Alice")
    end

    it "falls back to the channel id when nothing else is available" do
      client = FakeSlack.new(channels: [{ "id" => "D8", "is_archived" => false }], users: [])
      expect(described_class.new(client).tap(&:load!).channels.first.label).to eq("D8")
    end
  end

  describe "#load_emoji" do
    it "combines custom and built-in emoji names" do
      fake = FakeSlack.new(emoji: { custom: ["pirate-ralph"], builtins: ["tada", "fire"] })
      loaded = described_class.new(fake).tap(&:load!)
      expect(loaded.emoji_names).to eq(%w[pirate-ralph tada fire])
      expect(loaded.emoji_error).to be_nil
    end

    it "dedupes names shared by the custom and built-in sets" do
      fake = FakeSlack.new(emoji: { custom: ["tada"], builtins: ["tada"] })
      expect(described_class.new(fake).tap(&:load!).emoji_names).to eq(["tada"])
    end

    it "records the error and empties the menu when emoji.list fails" do
      fake = FakeSlack.new
      allow(fake).to receive(:emoji_list).and_raise(StandardError, "missing scope")
      loaded = described_class.new(fake).tap(&:load!)
      expect(loaded.emoji_names).to eq([])
      expect(loaded.emoji_error).to eq("missing scope")
    end

    it "is empty before load!" do
      expect(store.emoji_names).to eq([])
      expect(store.emoji_error).to be_nil
    end
  end

  describe "#filter" do
    before { store.load! }

    it "returns everything for a blank query" do
      expect(store.filter("")).to eq(store.channels)
      expect(store.filter("   ")).to eq(store.channels)
    end

    it "matches labels case-insensitively by substring" do
      expect(store.filter("APPLE").map(&:id)).to eq(%w[C1])
      expect(store.filter("e").map(&:id)).to include("C2", "C9")
    end
  end

  describe "history cache" do
    before { store.load! }

    it "loads, normalizes (oldest first), and caches" do
      msgs = store.history("C1")
      expect(msgs.map { |m| m[:ts] }).to eq(%w[100.0 200.0])
      expect(msgs.first[:author]).to eq("Alice")
      expect(store.cached?("C1")).to be(true)
      expect(client.history_calls.size).to eq(1)

      store.history("C1")
      expect(client.history_calls.size).to eq(1)
    end

    it "refresh reloads from the API" do
      store.history("C1")
      store.refresh("C1")
      expect(client.history_calls.size).to eq(2)
    end

    it "uncache drops the entry" do
      store.history("C1")
      store.uncache("C1")
      expect(store.cached?("C1")).to be(false)
    end

    it "resolves user mentions and link entities in text" do
      msgs = store.history("C1")
      expect(msgs.first[:text]).to eq("first @bob see example")
    end

    it "extracts deduped mentions with resolved names" do
      client.history_data["C1"] << message(ts: "250.0", user: "U1", text: "ping <@U2> and <@U2|bob> and <@U1> plus <https://x.io|https://x.io> <@U9>")
      mention = store.history("C1").last[:mentions]
      expect(mention).to eq([{ id: "U2", name: "bob" }, { id: "U1", name: "Alice" }, { id: "U9", name: "U9" }])
    end

    it "ignores mentions inside code spans and blocks" do
      client.history_data["C1"] << message(ts: "350.0", user: "U1", text: "use `<@U2>` or\n```\n<@U1>\n```")
      expect(store.history("C1").last[:mentions]).to eq([])
    end

    it "unescapes HTML entities" do
      client.history_data["C1"] << message(ts: "300.0", user: "U1", text: "a &amp; b &lt;c&gt; &#39;d&#39;")
      expect(store.history("C1").last[:text]).to eq("a & b <c> 'd'")
    end
  end

  describe "#ingest_event" do
    before { store.history("C1") }

    def event(ts:, **extra)
      { "type" => "message", "channel" => "C1", "ts" => ts, "user" => "U1", "text" => "x" }.merge(extra.transform_keys(&:to_s))
    end

    it "appends in-order messages" do
      expect(store.ingest_event(event(ts: "300.0"))).to be(true)
      expect(store.history("C1").map { |m| m[:ts] }).to eq(%w[100.0 200.0 300.0])
    end

    it "inserts out-of-order messages at the right position" do
      store.ingest_event(event(ts: "150.0"))
      expect(store.history("C1").map { |m| m[:ts] }).to eq(%w[100.0 150.0 200.0])
    end

    it "rejects duplicate timestamps" do
      expect(store.ingest_event(event(ts: "100.0"))).to be(false)
      expect(store.history("C1").size).to eq(2)
    end

    it "rejects events for uncached channels" do
      expect(store.ingest_event(event(ts: "1.0").merge("channel" => "NOPE"))).to be(false)
    end

    it "ignores non-message events" do
      expect(store.ingest_event("type" => "reaction_added", "channel" => "C1")).to be(false)
      expect(store.ingest_event(nil)).to be(false)
    end

    it "skips edit/delete subtypes but keeps bot messages" do
      expect(store.ingest_event(event(ts: "400.0", subtype: "message_changed"))).to be(false)
      expect(store.ingest_event(event(ts: "400.0", subtype: "bot_message", "user" => nil))).to be(true)
      expect(store.history("C1").last[:author]).to eq("slack")
    end
  end

  describe "#ingest_event reactions" do
    before do
      store.load!
      client.history_data["C1"] = [
        message(ts: "100.0", user: "U1", text: "react to me", reactions: [{ "name" => "tada", "count" => 1 }]),
        message(ts: "200.0", user: "U2", text: "no reactions"),
      ]
      store.history("C1")
    end

    def reaction_event(name, ts: "100.0", type: "reaction_added")
      {
        "type" => type,
        "reaction" => name,
        "user" => "U2",
        "item" => { "type" => "message", "channel" => "C1", "ts" => ts },
      }
    end

    it "normalizes reactions from history" do
      expect(store.history("C1").first[:reactions]).to eq("tada" => 1)
      expect(store.history("C1").last[:reactions]).to eq({})
    end

    it "increments existing and new reactions" do
      expect(store.ingest_event(reaction_event("tada"))).to be(true)
      expect(store.ingest_event(reaction_event("pirate-ralph"))).to be(true)
      reactions = store.history("C1").first[:reactions]
      expect(reactions).to eq("tada" => 2, "pirate-ralph" => 1)
    end

    it "decrements and removes at zero" do
      store.ingest_event(reaction_event("tada", type: "reaction_removed"))
      expect(store.history("C1").first[:reactions]).to eq({})
    end

    it "rejects reactions for unknown messages" do
      expect(store.ingest_event(reaction_event("tada", ts: "999.0"))).to be(false)
    end

    it "rejects reactions on non-message items" do
      event = reaction_event("tada").merge("item" => { "type" => "file", "channel" => "C1" })
      expect(store.ingest_event(event)).to be(false)
    end
  end

  describe "sidebar support" do
    before { store.load! }

    it "indexes channels by id" do
      expect(store.channel_by_id["C1"].label).to eq("apple")
      expect(store.channel_by_id.keys).to include("D2", "C2")
    end

    it "peeks the latest ts without caching" do
      expect(store.peek_latest_ts("C1")).to eq(200.0)
      expect(store.cached?("C1")).to be(false)
    end

    it "tracks unread state per channel" do
      expect(store.unread?("C1")).to be(false)
      store.mark_unread("C1", 5.0)
      store.mark_unread("C1", 3.0)
      expect(store.unread?("C1")).to be(true)
      expect(store.unread_since("C1")).to eq(5.0)
      store.mark_read("C1")
      expect(store.unread?("C1")).to be(false)
      expect(store.unread_since("C1")).to be_nil
    end

    it "reports the latest cached ts" do
      expect(store.latest_ts("C1")).to be_nil
      store.history("C1")
      expect(store.latest_ts("C1")).to eq(200.0)
    end
  end

  describe "threads" do
    before do
      store.load!
      client.history_data["C1"] = [
        message(ts: "100.0", user: "U1", text: "parent", thread_ts: "100.0", reply_count: 2),
      ]
      client.replies_data["C1:100.0"] =
        (2..4).map { |i| message(ts: "#{i}.0", user: "U2", text: "reply #{i}", thread_ts: "100.0") }
      store.history("C1")
    end

    it "normalizes thread metadata" do
      msg = store.history("C1").first
      expect(msg[:thread_ts]).to eq("100.0")
      expect(msg[:reply_count]).to eq(2)
    end

    it "fetches and caches thread messages oldest first" do
      msgs = store.thread("C1", "100.0")
      expect(msgs.map { |m| m[:ts] }).to eq(%w[2.0 3.0 4.0])
      expect(store.thread_cached?("C1", "100.0")).to be(true)
      expect(client.replies_calls.size).to eq(1)

      store.thread("C1", "100.0")
      expect(client.replies_calls.size).to eq(1)
    end

    it "refresh_thread refetches" do
      store.thread("C1", "100.0")
      store.refresh_thread("C1", "100.0")
      expect(client.replies_calls.size).to eq(2)
    end

    it "uncache_thread drops the entry" do
      store.thread("C1", "100.0")
      store.uncache_thread("C1", "100.0")
      expect(store.thread_cached?("C1", "100.0")).to be(false)
    end

    it "routes reply events into the open thread, not the channel history" do
      store.thread("C1", "100.0")
      event = { "type" => "message", "channel" => "C1", "ts" => "5.0", "user" => "U1", "text" => "reply", "thread_ts" => "100.0" }
      expect(store.ingest_event(event)).to be(true)
      expect(store.thread("C1", "100.0").map { |m| m[:ts] }).to eq(%w[2.0 3.0 4.0 5.0])
      expect(store.history("C1").map { |m| m[:ts] }).to eq(%w[100.0])
    end

    it "drops reply events for threads that are not cached" do
      event = { "type" => "message", "channel" => "C1", "ts" => "5.0", "user" => "U1", "text" => "reply", "thread_ts" => "100.0" }
      expect(store.ingest_event(event)).to be(false)
    end

    it "treats thread_ts equal to ts as a top-level message" do
      event = { "type" => "message", "channel" => "C1", "ts" => "6.0", "user" => "U1", "text" => "new thread", "thread_ts" => "6.0" }
      expect(store.ingest_event(event)).to be(true)
      expect(store.history("C1").map { |m| m[:ts] }).to eq(%w[6.0 100.0])
    end
  end

  describe "links" do
    it "extracts labeled links and bare urls from message text" do
      fake = FakeSlack.new(
        channels: [channel(id: "C1", kind: "public", label: "general")],
        history: {
          "C1" => [
            message(ts: "1.0", text: "see <https://example.com|our docs> and https://slack.com/help."),
          ],
        }
      )
      msgs = described_class.new(fake).tap(&:load!).history("C1")
      expect(msgs.first[:links]).to eq(
        [
          { url: "https://example.com", label: "our docs" },
          { url: "https://slack.com/help", label: "https://slack.com/help" },
        ]
      )
    end

    it "uses the url as the label when a link has no label text" do
      fake = FakeSlack.new(
        channels: [channel(id: "C1", kind: "public", label: "general")],
        history: { "C1" => [message(ts: "1.0", text: "<https://x.co>")] }
      )
      msgs = described_class.new(fake).tap(&:load!).history("C1")
      expect(msgs.first[:links]).to eq([{ url: "https://x.co", label: "https://x.co" }])
    end

    it "does not treat urls inside other markup as bare links" do
      fake = FakeSlack.new(
        channels: [channel(id: "C1", kind: "public", label: "general")],
        history: { "C1" => [message(ts: "1.0", text: "ping <@U1> in #general")] }
      )
      msgs = described_class.new(fake).tap(&:load!).history("C1")
      expect(msgs.first[:links]).to eq([])
    end

    it "keeps a single closing paren that balances an opening one" do
      expect(described_class.clean_url("https://en.wikipedia.org/wiki/Ruby_(programming_language)")).to eq(
        "https://en.wikipedia.org/wiki/Ruby_(programming_language)"
      )
      expect(described_class.clean_url("https://x.co/a)")).to eq("https://x.co/a")
    end
  end

  describe "code formatting" do
    let(:cs) { described_class::CODE_START }
    let(:ce) { described_class::CODE_END }

    def rendered(text)
      fake = FakeSlack.new(
        channels: [channel(id: "C1", kind: "public", label: "general")],
        users: [user(id: "U1", name: "alice", display: "Alice")],
        history: { "C1" => [message(ts: "1.0", text: text)] }
      )
      described_class.new(fake).tap(&:load!).history("C1").first[:text]
    end

    def links_for(text)
      fake = FakeSlack.new(
        channels: [channel(id: "C1", kind: "public", label: "general")],
        history: { "C1" => [message(ts: "1.0", text: text)] }
      )
      described_class.new(fake).tap(&:load!).history("C1").first[:links]
    end

    it "leaves inline code content verbatim while transforming the rest" do
      out = rendered("run `<@U1> & https://x.co|y` ok <@U1> &amp; fine")
      expect(out).to eq("run #{cs}<@U1> & https://x.co|y#{ce} ok @Alice & fine")
    end

    it "marks fenced code blocks and trims their surrounding newlines" do
      out = rendered("before\n```\nlet x = 1 < 2 &amp; 3\n```\nafter")
      expect(out).to eq("before\n#{cs}let x = 1 < 2 &amp; 3#{ce}\nafter")
    end

    it "supports several inline spans in one message" do
      out = rendered("a `one` b `two` c")
      expect(out).to eq("a #{cs}one#{ce} b #{cs}two#{ce} c")
    end

    it "leaves unmatched backticks literal" do
      expect(rendered("a ` b")).to eq("a ` b")
      expect(rendered("unclosed ``` block")).to eq("unclosed ``` block")
    end

    it "does not extract links from inside code" do
      expect(links_for("`https://in-code.co` and <https://out.co|out>")).to eq(
        [{ url: "https://out.co", label: "out" }]
      )
      expect(links_for("```\nhttps://block.co\n```\nsee https://plain.co")).to eq(
        [{ url: "https://plain.co", label: "https://plain.co" }]
      )
    end
  end
end
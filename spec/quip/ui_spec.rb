# frozen_string_literal: true

require "tmpdir"
require "quip/ui"
require "quip/store"
require "quip/config"

RSpec.describe Quip::UI do
  subject(:ui) { described_class.new(client: double("client"), store: store, me: me) }
  let(:me) { { "user" => "aji", "team" => "thoughtbot" } }
  let(:store) do
    inst = instance_double(Quip::Store, channels: [], history: {})
    allow(inst).to receive(:filter).and_return([])
    inst
  end

  describe "#title_line" do
    it "shows user and team" do
      expect(ui.send(:title_line)).to include("aji @ thoughtbot")
    end

    it "emits well-formed escape sequences" do
      title = ui.send(:title_line)
      expect(title).to start_with("\e[1mquip v")
      expect(title).not_to include("\e[\e[")
    end

    it "shows a live indicator when connected" do
      ui.realtime_state = :connected
      expect(ui.send(:title_line)).to include("live")
    end

    it "shows a reconnecting indicator when disconnected" do
      ui.realtime_state = :disconnected
      expect(ui.send(:title_line)).to include("reconnecting")
    end

    it "shows no indicator without realtime" do
      expect(ui.send(:title_line)).not_to include("live", "reconnecting")
    end
  end

  describe "#message_lines" do
    let(:t) { Time.at(1_700_000_000) }

    def lines_for(text:, **extra)
      ui.send(:message_lines, { ts: t.to_s, user: "U1", author: "Alice", text: text, subtype: nil }.merge(extra), t, 60)
    end

    it "renders time, author and text on the first line" do
      out = lines_for(text: "hello world")
      expect(out.size).to eq(1)
      expect(out.first).to include("Alice", "hello world")
    end

    it "wraps long messages with an indent under the author" do
      out = lines_for(text: "word " * 40)
      expect(out.size).to be > 1
      expect(out[1]).not_to include("Alice")
      out.each { |l| expect(ui.send(:visible_width, l)).to be <= 60 }
    end

    it "preserves embedded newlines as blank lines" do
      out = lines_for(text: "a\n\nb")
      expect(out.size).to eq(3)
      expect(out[1].strip).to eq("")
      expect(out[2]).to include("b")
    end

    it "renders subtype placeholders for empty-text messages" do
      out = lines_for(text: "", subtype: "file_comment")
      expect(out.first).to include("[file_comment]")
    end

    it "puts reactions on their own line below the message" do
      out = lines_for(text: "yo", reactions: { "tada" => 2, "pirate-ralph" => 1 })
      expect(out.size).to eq(2)
      expect(out.first).to include("yo")
      expect(out.first).not_to include("tada")
      expect(out.last).to include(
        "\e[#{ui.send(:emoji_color, "tada")}m:tada:\e[0m 2",
        "\e[#{ui.send(:emoji_color, "pirate-ralph")}m:pirate-ralph:\e[0m 1"
      )
    end

    it "aligns the reaction line under the author name, not the message body" do
      out = lines_for(text: "yo", reactions: { "joy" => 1 })
      author_column = "#{t.strftime("%H:%M")}  ".length
      body_column = author_column + "Alice".length + 2
      leading = out.last[/\A */].length
      expect(leading).to eq(author_column)
      expect(leading).not_to eq(body_column)
      expect(out.last).not_to include("Alice")
    end

    it "adds no extra line without reactions" do
      expect(lines_for(text: "yo", reactions: {})).to eq(lines_for(text: "yo"))
    end

    it "puts the reply indicator on its own line above the reactions" do
      out = lines_for(text: "yo", reply_count: 2, reactions: { "joy" => 1 })
      expect(out.size).to eq(3)
      expect(out.first).to include("yo")
      expect(out.first).not_to include("↳")
      expect(out[1].strip).to eq("↳ 2 replies")
      expect(out.last).to include("joy")
    end

    it "aligns the reply indicator line under the author name" do
      out = lines_for(text: "yo", reply_count: 1)
      author_column = "#{t.strftime("%H:%M")}  ".length
      body_column = author_column + "Alice".length + 2
      leading = out.last[/\A */].length
      expect(leading).to eq(author_column)
      expect(leading).not_to eq(body_column)
    end

    it "adds no extra line without replies" do
      expect(lines_for(text: "yo", reply_count: 0)).to eq(lines_for(text: "yo"))
    end
  end

  describe "#fit / #truncate_visible" do
    it "pads short strings to width" do
      expect(ui.send(:visible_width, ui.send(:fit, "ab", 5))).to eq(5)
    end

    it "truncates long strings without breaking ANSI sequences" do
      styled = ui.send(:colorize, "abcdefgh", 31)
      fitted = ui.send(:fit, styled, 4)
      expect(ui.send(:visible_width, fitted)).to eq(4)
      expect(fitted).to include("\e[31m")
    end

    it "measures visible width ignoring ANSI" do
      expect(ui.send(:visible_width, ui.send(:colorize, "hello", 32))).to eq(5)
    end
  end

  describe "store interaction" do
    let(:channel) { Quip::Store::Channel.new(id: "C1", kind: "public", label: "general") }
    let(:store) do
      inst = instance_double(
        Quip::Store,
        channels: [channel],
        cached?: true,
        history: [
          { ts: "1.0", user: "U1", author: "Alice", text: "hi", subtype: nil },
        ]
      )
      allow(inst).to receive(:filter).and_return([channel])
      inst
    end

    it "renders cached messages" do
      out = ui.send(:channel_lines, 10, 60)
      expect(out.join).to include("Alice", "hi")
    end

    it "keeps the gutter column when the sidebar has focus" do
      ui.instance_variable_set(:@focus, :sidebar)
      out = ui.send(:channel_lines, 10, 60)
      expect(out[1]).to start_with("  ")
      expect(out.join).not_to include("▸")
    end

    it "shows the cursor marker only when messages have focus" do
      ui.instance_variable_set(:@focus, :messages)
      ui.instance_variable_set(:@msg_cursor, 0)
      out = ui.send(:channel_lines, 10, 60)
      expect(out[1]).to start_with("▸ ")
    end

    it "shows loading when the channel is not cached" do
      allow(store).to receive(:cached?).and_return(false)
      expect(ui.send(:channel_lines, 10, 60).first).to include("loading")
    end

    it "shows the error when a fetch failed" do
      ui.instance_variable_set(:@fetch_errors, { "C1" => "boom" })
      expect(ui.send(:channel_lines, 10, 60).first).to include("failed to load", "boom")
    end
  end

  describe "threads" do
    let(:channel) { Quip::Store::Channel.new(id: "C1", kind: "public", label: "general") }
    let(:history) do
      [
        { ts: "1.0", user: "U1", author: "Alice", text: "parent", subtype: nil, thread_ts: "1.0", reply_count: 1 },
      ]
    end
    let(:thread_msgs) do
      [
        { ts: "1.0", user: "U1", author: "Alice", text: "parent", subtype: nil, thread_ts: "1.0", reply_count: 1 },
        { ts: "2.0", user: "U2", author: "Bob", text: "reply", subtype: nil, thread_ts: "1.0", reply_count: 0 },
      ]
    end
    let(:store) do
      inst = instance_double(
        Quip::Store,
        channels: [channel],
        cached?: true,
        history: history,
        thread: thread_msgs
      )
      allow(inst).to receive(:filter).and_return([channel])
      inst
    end

    it "opens a thread for the cursor message" do
      ui.instance_variable_set(:@visible, [channel])
      ui.instance_variable_set(:@focus, :messages)
      ui.instance_variable_set(:@msg_cursor, 0)
      ui.send(:open_thread)
      expect(store).to have_received(:thread).with("C1", "1.0")
      expect(ui.instance_variable_get(:@mode)).to eq(:thread)
      expect(ui.instance_variable_get(:@thread)).to eq({ channel_id: "C1", ts: "1.0" })
    end

    it "does nothing when focus is on the sidebar" do
      ui.instance_variable_set(:@visible, [channel])
      ui.send(:open_thread)
      expect(ui.instance_variable_get(:@mode)).to eq(:list)
    end

    it "reports fetch failures without entering thread mode" do
      allow(store).to receive(:thread).and_raise("boom")
      ui.instance_variable_set(:@visible, [channel])
      ui.instance_variable_set(:@focus, :messages)
      ui.instance_variable_set(:@msg_cursor, 0)
      ui.send(:open_thread)
      expect(ui.instance_variable_get(:@mode)).to eq(:list)
      expect(ui.instance_variable_get(:@status)).to eq(["thread failed: boom", true])
    end

    it "closes back to the channel view" do
      ui.instance_variable_set(:@mode, :thread)
      ui.instance_variable_set(:@thread, { channel_id: "C1", ts: "1.0" })
      ui.send(:close_thread)
      expect(ui.instance_variable_get(:@mode)).to eq(:list)
      expect(ui.instance_variable_get(:@thread)).to be_nil
    end

    it "renders parent and replies in thread mode" do
      ui.instance_variable_set(:@mode, :thread)
      ui.instance_variable_set(:@thread, { channel_id: "C1", ts: "1.0" })
      out = ui.send(:pane_message_lines, 10, 60)
      expect(out.join).to include("parent", "reply")
    end

    it "keeps the gutter column in thread view" do
      ui.instance_variable_set(:@mode, :thread)
      ui.instance_variable_set(:@thread, { channel_id: "C1", ts: "1.0" })
      out = ui.send(:thread_lines, 10, 60)
      expect(out[1]).to start_with("  ")
      expect(out.join).not_to include("▸")
    end

    it "keeps the thread view visible while composing a reply" do
      ui.instance_variable_set(:@mode, :compose)
      ui.instance_variable_set(:@compose_in_thread, true)
      ui.instance_variable_set(:@thread, { channel_id: "C1", ts: "1.0" })
      expect(ui.send(:pane_header, 60)).to include("↳ thread")
      expect(ui.send(:pane_message_lines, 10, 60).join).to include("parent", "reply")
    end

    it "posts compose text as a thread reply" do
      client = double("client")
      ui2 = described_class.new(client: client, store: store, me: me)
      allow(ui2).to receive(:render)
      ui2.instance_variable_set(:@visible, [channel])
      ui2.instance_variable_set(:@mode, :compose)
      ui2.instance_variable_set(:@compose_in_thread, true)
      ui2.instance_variable_set(:@thread, { channel_id: "C1", ts: "1.0" })
      ui2.instance_variable_set(:@compose, "my reply")
      expect(client).to receive(:post).with(channel: "C1", text: "my reply", thread_ts: "1.0")
      expect(store).to receive(:refresh_thread).with("C1", "1.0")
      ui2.send(:send_compose)
      expect(ui2.instance_variable_get(:@mode)).to eq(:thread)
      expect(ui2.instance_variable_get(:@compose_in_thread)).to eq(false)
    end
  end

  describe "#thread_suffix and gutter" do
    it "shows pluralized reply counts" do
      expect(ui.send(:thread_suffix, reply_count: 3)).to eq("↳ 3 replies")
      expect(ui.send(:thread_suffix, reply_count: 1)).to eq("↳ 1 reply")
      expect(ui.send(:thread_suffix, reply_count: 0)).to eq("")
      expect(ui.send(:thread_suffix, {})).to eq("")
    end

    it "marks only the cursor message with the gutter" do
      msgs = [
        { ts: "1.0", user: "U1", author: "Alice", text: "one", subtype: nil },
        { ts: "1.1", user: "U2", author: "Bob", text: "two", subtype: nil },
      ]
      lines, starts = ui.send(:wrap_messages, msgs, 60, gutter: true, cursor: 1)
      expect(lines[starts[1]]).to include("▸")
      expect(lines[starts[0]]).to include("  #{Time.at(1.0).strftime("%H:%M")}")
      expect(lines[starts[0]]).not_to include("▸")
    end

    it "moves the message cursor within bounds" do
      channel = Quip::Store::Channel.new(id: "C1", kind: "public", label: "general")
      msgs = (1..5).map { |i| { ts: "#{i}.0", user: "U1", author: "A", text: "m#{i}", subtype: nil } }
      store = instance_double(Quip::Store, channels: [channel], cached?: true, history: msgs)
      allow(store).to receive(:filter).and_return([channel])
      ui2 = described_class.new(client: double("client"), store: store, me: me)
      ui2.instance_variable_set(:@visible, [channel])
      ui2.instance_variable_set(:@focus, :messages)
      ui2.send(:move_msg_cursor, 1)
      ui2.send(:move_msg_cursor, -10)
      expect(ui2.instance_variable_get(:@msg_cursor)).to eq(0)
      ui2.send(:move_msg_cursor, 100)
      expect(ui2.instance_variable_get(:@msg_cursor)).to eq(4)
    end
  end

  describe "#next_fetch_target" do
    let(:channels) do
      (1..5).map { |i| Quip::Store::Channel.new(id: "C#{i}", kind: "public", label: "c#{i}") }
    end
    let(:store) do
      inst = instance_double(Quip::Store, channels: channels, cached?: false)
      allow(inst).to receive(:filter).and_return(channels)
      inst
    end

    it "returns the selected channel id first" do
      ui.instance_variable_set(:@visible, channels)
      expect(ui.send(:next_fetch_target)).to eq("C1")
    end

    it "prefers the nearest uncached neighbor" do
      allow(store).to receive(:cached?) { |id| id != "C2" }
      ui.instance_variable_set(:@visible, channels)
      ui.instance_variable_set(:@selected, 1)
      expect(ui.send(:next_fetch_target)).to eq("C2")
    end

    it "skips channels with recorded fetch errors" do
      allow(store).to receive(:cached?).and_return(false)
      ui.instance_variable_set(:@visible, channels)
      ui.instance_variable_set(:@fetch_errors, { "C1" => "boom" })
      expect(ui.send(:next_fetch_target)).to eq("C2")
    end

    it "returns nil when everything nearby is cached" do
      allow(store).to receive(:cached?).and_return(true)
      ui.instance_variable_set(:@visible, channels)
      expect(ui.send(:next_fetch_target)).to be_nil
    end
  end

  describe "filter" do
    let(:general) { Quip::Store::Channel.new(id: "C1", kind: "public", label: "general") }
    let(:random) { Quip::Store::Channel.new(id: "C2", kind: "public", label: "random") }
    let(:all) { [general, random] }
    let(:store) do
      inst = instance_double(Quip::Store, channels: all, history: {})
      allow(inst).to receive(:filter) do |q|
        q.to_s.empty? ? all : all.select { |c| c.label.include?(q) }
      end
      inst
    end

    it "clears the previous filter and shows the full list when opening with /" do
      ui = described_class.new(client: double("client"), store: store, me: me)
      ui.instance_variable_set(:@filter, "gen")
      ui.instance_variable_set(:@visible, [general])
      ui.send(:list_key, "/")
      expect(ui.instance_variable_get(:@filter)).to eq("")
      expect(ui.instance_variable_get(:@visible)).to eq(all)
      expect(ui.instance_variable_get(:@mode)).to eq(:filter)
    end

    it "exits to the unfiltered list when Enter sends an empty filter" do
      ui = described_class.new(client: double("client"), store: store, me: me)
      ui.send(:list_key, "/")
      ui.send(:filter_key, :enter)
      expect(ui.instance_variable_get(:@mode)).to eq(:list)
      expect(ui.instance_variable_get(:@filter)).to eq("")
      expect(ui.instance_variable_get(:@visible)).to eq(all)
    end
  end

  describe "grouped sidebar" do
    let(:general) { Quip::Store::Channel.new(id: "C1", kind: "public", label: "general") }
    let(:random) { Quip::Store::Channel.new(id: "C2", kind: "public", label: "random") }
    let(:bob) { Quip::Store::Channel.new(id: "D1", kind: "dm", label: "Bob") }
    let(:all) { [general, random, bob] }
    let(:by_id) { all.to_h { |c| [c.id, c] } }
    let(:store) do
      inst = instance_double(Quip::Store, channels: all, channel_by_id: by_id, cached?: false, history: [])
      allow(inst).to receive(:filter).and_return(all)
      allow(inst).to receive(:unread?).and_return(false)
      allow(inst).to receive(:unread_since).and_return(nil)
      allow(inst).to receive(:mark_read)
      inst
    end
    let(:config) { Quip::Config.new(groups: [{ "name" => "Team", "channels" => %w[C1 C2] }], channels: ["D1"]) }

    def build(config:, state: nil)
      described_class.new(client: double("client"), store: store, me: me, config: config, state: state)
    end

    def entry_labels(entries)
      entries.map { |e| e[:kind] == :header ? "header:#{e[:name]}" : e[:channel].label }
    end

    it "starts in pinned mode when channels are pinned" do
      expect(build(config: config).instance_variable_get(:@sidebar_mode)).to eq(:pinned)
    end

    it "starts in all mode when nothing is pinned" do
      expect(build(config: Quip::Config.new).instance_variable_get(:@sidebar_mode)).to eq(:all)
    end

    it "renders ungrouped channels first, then groups" do
      expect(entry_labels(build(config: config).send(:sidebar_entries))).to eq(["Bob", "header:Team", "general", "random"])
    end

    it "sorts unread channels to the top of their group" do
      allow(store).to receive(:unread?) { |id| id == "C2" }
      allow(store).to receive(:unread_since).and_return(5.0)
      expect(entry_labels(build(config: config).send(:sidebar_entries))).to eq(["Bob", "header:Team", "random", "general"])
    end

    it "hides groups with no matches while filtering" do
      ui = build(config: config)
      ui.instance_variable_set(:@filter, "gen")
      ui.instance_variable_set(:@visible, [general])
      expect(entry_labels(ui.send(:sidebar_entries))).to eq(["header:Team", "general"])
    end

    it "keeps the selection on the same channel when the list re-sorts" do
      ui = build(config: config)
      ui.send(:move_selection, 1)
      expect(ui.send(:current_channel).id).to eq("C1")
      allow(store).to receive(:unread?) { |id| id == "C2" }
      allow(store).to receive(:unread_since).and_return(5.0)
      ui.send(:refresh_sidebar_preserving_selection)
      expect(ui.send(:current_channel).id).to eq("C1")
      expect(entry_labels(ui.send(:sidebar_entries))).to eq(["Bob", "header:Team", "random", "general"])
    end

    it "marks unread entries with a dot and bold label" do
      allow(store).to receive(:unread?).and_return(true)
      line = build(config: config).send(:channel_entry, general, false)
      expect(line).to include("●")
      expect(line).to start_with("\e[32m●\e[0m ")
      expect(line).to include("\e[1mgeneral\e[0m")
      expect(line).not_to include("\e[\e[")
    end

    it "pins the selected channel through the prompt and persists" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "config.yml")
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("QUIP_CONFIG").and_return(path)
        cfg = Quip::Config.new
        ui = build(config: cfg, state: Quip::State.new)
        ui.send(:start_prompt, :pin)
        ui.instance_variable_set(:@prompt_input, "Team")
        ui.send(:confirm_prompt)
        expect(cfg.group_name_for("C1")).to eq("Team")
        expect(File.exist?(path)).to be(true)
        expect(ui.instance_variable_get(:@sidebar_mode)).to eq(:pinned)
        expect(ui.instance_variable_get(:@status)).to eq(["pinned general to Team", false])
      end
    end

    it "unpins the selected channel" do
      cfg = Quip::Config.new(channels: %w[C1])
      allow(cfg).to receive(:save)
      ui = build(config: cfg)
      ui.send(:unpin_selected)
      expect(cfg.pinned?("C1")).to be(false)
      expect(ui.instance_variable_get(:@status)).to eq(["unpinned general", false])
    end

    it "syncs read state for the selected pinned channel" do
      cfg = Quip::Config.new(channels: %w[C1])
      allow(store).to receive(:unread?).and_return(true)
      allow(store).to receive(:mark_read)
      allow(store).to receive(:cached?).and_return(true)
      allow(store).to receive(:latest_ts).and_return(9.0)
      state = Quip::State.new("C1" => "1.0")
      allow(state).to receive(:save)
      ui = build(config: cfg, state: state)
      ui.send(:sync_read_state)
      expect(store).to have_received(:mark_read).with("C1")
      expect(state.seen("C1")).to eq("9.0")
    end

    it "marks pinned non-selected channels unread on realtime messages" do
      cfg = Quip::Config.new(channels: %w[C1 C2])
      allow(store).to receive(:ingest_event).and_return(true)
      allow(store).to receive(:mark_unread)
      ui = build(config: cfg, state: Quip::State.new)
      ui.handle_realtime_event({ "type" => "message", "channel" => "C2", "ts" => "5.0" })
      expect(store).to have_received(:mark_unread).with("C2", 5.0)
    end

    it "does not mark the selected channel unread on its own messages" do
      cfg = Quip::Config.new(channels: %w[C1])
      allow(store).to receive(:ingest_event).and_return(true)
      allow(store).to receive(:mark_unread)
      allow(store).to receive(:cached?).and_return(true)
      state = Quip::State.new
      allow(state).to receive(:save)
      ui = build(config: cfg, state: state)
      ui.handle_realtime_event({ "type" => "message", "channel" => "C1", "ts" => "5.0" })
      expect(store).not_to have_received(:mark_unread)
      expect(state.seen("C1")).to eq("5.0")
    end

    it "baselines unseen channels and flags newer ones when scanning" do
      cfg = Quip::Config.new(channels: %w[C1 C2])
      allow(store).to receive(:peek_latest_ts).with("C1").and_return(9.0)
      allow(store).to receive(:peek_latest_ts).with("C2").and_return(1.0)
      allow(store).to receive(:mark_unread)
      state = Quip::State.new("C2" => "0.5")
      allow(state).to receive(:save)
      ui = build(config: cfg, state: state)
      ui.send(:scan_channel, "C1")
      ui.send(:scan_channel, "C2")
      expect(state.seen("C1")).to eq("9.0")
      expect(store).to have_received(:mark_unread).with("C2", 1.0)
    end
  end

  describe "links" do
    let(:channel) { Quip::Store::Channel.new(id: "C1", kind: "public", label: "general") }
    let(:msgs) do
      [
        {
          ts: "1.0", user: "U1", author: "Alice", subtype: nil, text: "see our docs",
          links: [
            { url: "https://example.com/docs", label: "our docs" },
            { url: "https://x.co", label: "https://x.co" },
          ]
        },
        { ts: "2.0", user: "U2", author: "Bob", subtype: nil, text: "plain" },
      ]
    end
    let(:store) do
      inst = instance_double(Quip::Store, channels: [channel], cached?: true, history: msgs)
      allow(inst).to receive(:filter).and_return([channel])
      inst
    end

    def focus_message(index)
      ui.instance_variable_set(:@visible, [channel])
      ui.instance_variable_set(:@focus, :messages)
      ui.instance_variable_set(:@msg_cursor, index)
    end

    def open_picker
      focus_message(0)
      ui.send(:open_links)
    end

    describe "#colorize_links" do
      it "colors bare urls blue" do
        out = ui.send(:colorize_links, "go https://x.co/a now", [])
        expect(out).to include("\e[34mhttps://x.co/a\e[0m")
      end

      it "colors labeled link labels blue" do
        links = [{ url: "https://example.com/docs", label: "our docs" }]
        expect(ui.send(:colorize_links, "see our docs", links)).to include("\e[34mour docs\e[0m")
      end

      it "leaves plain text untouched" do
        expect(ui.send(:colorize_links, "hello", [])).to eq("hello")
      end
    end

    it "renders links blue inside messages" do
      focus_message(0)
      lines, = ui.send(:wrap_messages, msgs, 60, gutter: false)
      expect(lines.join).to include("\e[34m")
    end

    describe "#open_links" do
      it "opens the only link directly for single-link messages" do
        single = [{ ts: "9.0", user: "U1", author: "Alice", subtype: nil, text: "one", links: [{ url: "https://one.co", label: "https://one.co" }] }]
        allow(store).to receive(:history).and_return(single)
        allow(ui).to receive(:open_link)
        focus_message(0)
        ui.send(:open_links)
        expect(ui).to have_received(:open_link).with("https://one.co")
        expect(ui.instance_variable_get(:@mode)).to eq(:list)
      end

      it "enters picker mode for messages with several links" do
        open_picker
        expect(ui.instance_variable_get(:@mode)).to eq(:link)
        expect(ui.instance_variable_get(:@link_cursor)).to eq(0)
      end

      it "reports when the focused message has no links" do
        focus_message(1)
        ui.send(:open_links)
        expect(ui.instance_variable_get(:@mode)).to eq(:list)
        expect(ui.instance_variable_get(:@status)).to eq(["no links in this message", false])
      end

      it "does nothing when focus is on the sidebar" do
        ui.instance_variable_set(:@visible, [channel])
        ui.send(:open_links)
        expect(ui.instance_variable_get(:@mode)).to eq(:list)
      end
    end

    describe "link picker mode" do
      it "renders labels and urls with the selection highlighted" do
        open_picker
        out = ui.send(:link_picker_lines, 10, 80).join("\n")
        expect(out).to include("our docs", "\e[2mhttps://example.com/docs\e[0m", "https://x.co")
        expect(ui.send(:link_picker_lines, 10, 80).first(3).last).to include("\e[7;1m")
      end

      it "moves the selection with j and k, clamping at the ends" do
        open_picker
        ui.send(:handle, :down)
        expect(ui.instance_variable_get(:@link_cursor)).to eq(1)
        ui.send(:handle, :down)
        expect(ui.instance_variable_get(:@link_cursor)).to eq(1)
        ui.send(:handle, :up)
        ui.send(:handle, :up)
        expect(ui.instance_variable_get(:@link_cursor)).to eq(0)
      end

      it "opens the selected link and returns to the list" do
        allow(ui).to receive(:open_link)
        open_picker
        ui.send(:handle, :down)
        ui.send(:handle, :enter)
        expect(ui).to have_received(:open_link).with("https://x.co")
        expect(ui.instance_variable_get(:@mode)).to eq(:list)
      end

      it "cancels back to the list with Esc" do
        open_picker
        ui.send(:handle, :esc)
        expect(ui.instance_variable_get(:@mode)).to eq(:list)
      end
    end

    describe "#open_link" do
      it "spawns the browser command detached and reports status" do
        allow(Process).to receive(:spawn).and_return(4321)
        allow(Process).to receive(:detach)
        ui.send(:open_link, "https://x.co")
        expect(Process).to have_received(:spawn).with(
          "open", "https://x.co", in: "/dev/null", out: "/dev/null", err: "/dev/null"
        )
        expect(Process).to have_received(:detach).with(4321)
        expect(ui.instance_variable_get(:@status)).to eq(["opening https://x.co", false])
      end

      it "maps non-macos platforms to xdg-open" do
        expect(ui.send(:browser_command, "https://x.co", "x86_64-linux")).to eq(["xdg-open", "https://x.co"])
      end
    end
  end

  describe "code formatting" do
    let(:cs) { Quip::Store::CODE_START }
    let(:ce) { Quip::Store::CODE_END }

    it "styles code spans yellow on grey and strips the markers" do
      out = ui.send(:render_message_text, "run #{cs}npm install#{ce} now", [])
      expect(out).to eq("run \e[#{described_class::CODE_STYLE}mnpm install\e[0m now")
    end

    it "does not colorize links inside code spans" do
      out = ui.send(:render_message_text, "#{cs}https://x.co#{ce} and https://y.co", [])
      expect(out).not_to include("\e[34mhttps://x.co")
      expect(out).to include("\e[34mhttps://y.co\e[0m")
    end

    it "does not colorize labeled link labels that only appear inside code" do
      links = [{ url: "https://x.co", label: "secret" }]
      out = ui.send(:render_message_text, "plain #{cs}secret#{ce}", links)
      expect(out).not_to include("\e[34m")
    end

    it "styles each line of a multiline code block" do
      out = ui.send(:render_message_text, "a\n#{cs}one\ntwo#{ce}\nb", [])
      expect(out).to eq("a\n\e[#{described_class::CODE_STYLE}mone\e[0m\n\e[#{described_class::CODE_STYLE}mtwo\e[0m\nb")
    end

    it "renders code-styled messages within message lines" do
      msgs = [{ ts: "1.0", user: "U1", author: "Alice", subtype: nil, text: "#{cs}git status#{ce}" }]
      lines, = ui.send(:wrap_messages, msgs, 60, gutter: false)
      expect(lines.join).to include("\e[#{described_class::CODE_STYLE}mgit status\e[0m")
    end
  end

  describe "author_color" do
    it "is deterministic across instances and independent of process hash salt" do
      ui2 = described_class.new(client: double("client"), store: store, me: me)
      expect(ui.send(:author_color, "U03CW2J5ALU")).to eq(ui2.send(:author_color, "U03CW2J5ALU"))
      expect(ui.send(:author_color, "U123")).to eq(described_class::PALETTE[Zlib.crc32("U123") % described_class::PALETTE.size])
    end

    it "spreads users across the palette" do
      colors = Array.new(24) { |i| ui.send(:author_color, "U#{format("%04d", i * 7919)}") }
      expect(colors.uniq.size).to be >= 6
    end

    it "grays out unknown authors" do
      expect(ui.send(:author_color, nil)).to eq(90)
    end
  end

  describe "emoji_color" do
    it "is deterministic across instances and independent of process hash salt" do
      ui2 = described_class.new(client: double("client"), store: store, me: me)
      expect(ui.send(:emoji_color, "joy")).to eq(ui2.send(:emoji_color, "joy"))
      expect(ui.send(:emoji_color, "tada")).to eq(described_class::PALETTE[Zlib.crc32("tada") % described_class::PALETTE.size])
    end

    it "spreads shortcodes across the palette" do
      colors = Array.new(24) { |i| ui.send(:emoji_color, "emoji#{format("%04d", i * 7919)}") }
      expect(colors.uniq.size).to be >= 6
    end
  end

  describe "emoji coloring" do
    let(:cs) { Quip::Store::CODE_START }
    let(:ce) { Quip::Store::CODE_END }

    def styled(text)
      ui.send(:render_message_text, text, [])
    end

    def emoji_span(name)
      "\e[#{ui.send(:emoji_color, name)}m:#{name}:\e[0m"
    end

    it "colors emoji shortcodes in message text" do
      expect(styled("ha :joy: yes")).to eq("ha #{emoji_span("joy")} yes")
    end

    it "gives each shortcode its own consistent color" do
      expect(styled(":tada: :joy: :tada:")).to eq(
        [emoji_span("tada"), emoji_span("joy"), emoji_span("tada")].join(" ")
      )
    end

    it "colors variant shortcodes with digits, underscores and dashes" do
      expect(styled(":tada: :wave_2: :plus-one:")).to eq(
        [emoji_span("tada"), emoji_span("wave_2"), emoji_span("plus-one")].join(" ")
      )
    end

    it "leaves single colons and empty pairs alone" do
      expect(styled("10:30 a:b : :x:")).to eq("10:30 a:b : #{emoji_span("x")}")
    end

    it "does not color emoji inside code spans" do
      expect(styled("plain :joy: #{cs}:joy:#{ce}")).to eq(
        "plain #{emoji_span("joy")} \e[#{described_class::CODE_STYLE}m:joy:\e[0m"
      )
    end

    it "colors emoji in reactions the same way as in text" do
      lines = ui.send(:message_lines, { ts: "1.0", user: "U1", author: "Alice", text: "ha :joy:", subtype: nil, reactions: { "joy" => 1 } }, Time.at(0), 60)
      expect(lines.join.scan(/\e\[\d+m:joy:\e\[0m/).size).to eq(2)
      expect(lines.join.scan(/#{Regexp.escape(emoji_span("joy"))}/).size).to eq(2)
    end
  end

  describe "mention coloring" do
    let(:mentions) { [{ id: "U2", name: "bob" }, { id: "U1", name: "Alice" }] }

    def styled(text, mentions:)
      ui.send(:render_message_text, text, [], mentions)
    end

    def mention_span(name, id)
      "\e[#{ui.send(:author_color, id)}m@#{name}\e[0m"
    end

    it "colors mentions with the mentioned user's author color" do
      out = styled("hi @bob and @Alice", mentions: mentions)
      expect(out).to eq("hi #{mention_span("bob", "U2")} and #{mention_span("Alice", "U1")}")
    end

    it "colors every occurrence of the same mention" do
      out = styled("@bob @bob", mentions: [{ id: "U2", name: "bob" }])
      expect(out.scan(/#{Regexp.escape(mention_span("bob", "U2"))}/).size).to eq(2)
    end

    it "does not color partial matches inside longer words" do
      out = styled("@bobby @bob@x", mentions: [{ id: "U2", name: "bob" }])
      expect(out).to eq("@bobby @bob@x")
    end

    it "colors mentions followed by punctuation" do
      out = styled("thanks @bob, ok @Alice.", mentions: mentions)
      expect(out).to include(mention_span("bob", "U2"), mention_span("Alice", "U1"))
    end

    it "leaves text untouched without mentions" do
      expect(styled("plain @bob", mentions: nil)).to eq("plain @bob")
      expect(styled("plain @bob", mentions: [])).to eq("plain @bob")
    end

    it "does not color mentions inside code spans" do
      cs = Quip::Store::CODE_START
      ce = Quip::Store::CODE_END
      out = styled("cc @bob #{cs}@bob#{ce}", mentions: mentions)
      expect(out.scan(/#{Regexp.escape(mention_span("bob", "U2"))}/).size).to eq(1)
      expect(out).to include("\e[#{described_class::CODE_STYLE}m@bob\e[0m")
    end

    it "colors mentions within rendered message lines" do
      m = { ts: "1.0", user: "U1", author: "Alice", subtype: nil, text: "ping @bob", mentions: [{ id: "U2", name: "bob" }] }
      lines = ui.send(:message_lines, m, Time.at(0), 60)
      expect(lines.first).to include(mention_span("bob", "U2"))
    end
  end

  describe "compose typeahead" do
    let(:users) { { "U1" => "Alice", "U2" => "bob", "U3" => "Bobby", "U4" => "carol" } }
    let(:channels) do
      [
        Quip::Store::Channel.new(id: "C1", kind: "public", label: "general"),
        Quip::Store::Channel.new(id: "C2", kind: "private", label: "secret-plans"),
        Quip::Store::Channel.new(id: "C3", kind: "public", label: "random"),
        Quip::Store::Channel.new(id: "D1", kind: "dm", label: "Bob"),
        Quip::Store::Channel.new(id: "G1", kind: "mpim", label: "team chat"),
      ]
    end
    let(:emoji_names) { %w[tada fire +1 wave rocket eyes white_check_mark] }
    let(:menu_store) do
      inst = instance_double(Quip::Store, channels: channels, history: {})
      allow(inst).to receive(:filter).and_return([])
      allow(inst).to receive(:users).and_return(users)
      allow(inst).to receive(:emoji_names).and_return(emoji_names)
      allow(inst).to receive(:emoji_error).and_return(nil)
      inst
    end
    let(:menu_ui) { described_class.new(client: double("client"), store: menu_store, me: me) }

    def compose(text)
      menu_ui.instance_variable_set(:@mode, :compose)
      menu_ui.instance_variable_set(:@compose, text)
    end

    describe "@ mentions" do
      it "has no query when no @ is pending at the end of the input" do
        compose("hey bob")
        expect(menu_ui.send(:typeahead)).to be_nil
      end

      it "extracts the trailing partial username after @" do
        compose("hey @bo")
        expect(menu_ui.send(:typeahead)[:trigger]).to eq("@")
        expect(menu_ui.send(:typeahead)[:query]).to eq("bo")
      end

      it "has no query once whitespace follows the @" do
        compose("hey @bob done")
        expect(menu_ui.send(:typeahead)).to be_nil
      end

      it "does not trigger mid-token" do
        compose("me@bob")
        expect(menu_ui.send(:typeahead)).to be_nil
      end

      it "matches case-insensitively, prefix matches first" do
        compose("@a")
        expect(menu_ui.send(:typeahead_matches).map { |m| m[:name] }).to eq(%w[Alice carol])
      end

      it "lists everyone for a bare @ in alphabetical order" do
        compose("@")
        expect(menu_ui.send(:typeahead_matches).map { |m| m[:name] }).to eq(%w[Alice bob Bobby carol])
      end

      it "caps the menu at the limit" do
        many = users.merge((1..10).to_h { |i| ["U#{i + 4}", "aa#{i}"] })
        allow(menu_store).to receive(:users).and_return(many)
        compose("@a")
        expect(menu_ui.send(:typeahead_matches).size).to eq(described_class::TYPEAHEAD_MENU_LIMIT)
      end

      it "completes the highlighted mention, replacing the partial token" do
        compose("hey @bo")
        menu_ui.send(:complete_typeahead)
        expect(menu_ui.instance_variable_get(:@compose)).to eq("hey @bob ")
      end

      it "inserts the selected mention with Enter and keeps compose open" do
        menu_ui.send(:handle, "i")
        menu_ui.send(:handle, "@")
        menu_ui.send(:handle, "b")
        menu_ui.send(:handle, :enter)
        expect(menu_ui.instance_variable_get(:@compose)).to eq("@bob ")
        expect(menu_ui.instance_variable_get(:@mode)).to eq(:compose)
      end

      it "sends on Enter when the menu is closed" do
        menu_ui.send(:handle, "i")
        menu_ui.send(:handle, "h")
        menu_ui.send(:handle, "i")
        menu_ui.send(:handle, :enter)
        expect(menu_ui.instance_variable_get(:@compose)).to eq("")
        expect(menu_ui.instance_variable_get(:@mode)).to eq(:list)
      end

      it "moves the menu cursor with arrows and clamps at the ends" do
        menu_ui.send(:handle, "i")
        menu_ui.send(:handle, "@")
        menu_ui.send(:handle, :down)
        expect(menu_ui.instance_variable_get(:@typeahead_cursor)).to eq(1)
        menu_ui.send(:handle, :up)
        menu_ui.send(:handle, :up)
        expect(menu_ui.instance_variable_get(:@typeahead_cursor)).to eq(0)
      end

      it "resets the cursor when typing or backspacing" do
        menu_ui.send(:handle, "i")
        menu_ui.send(:handle, "@")
        menu_ui.send(:handle, :down)
        menu_ui.send(:handle, "b")
        expect(menu_ui.instance_variable_get(:@typeahead_cursor)).to eq(0)
        menu_ui.send(:handle, :backspace)
        expect(menu_ui.instance_variable_get(:@typeahead_cursor)).to eq(0)
      end

      it "renders a menu line per match plus a header" do
        compose("@")
        lines = menu_ui.send(:typeahead_menu_lines, 80)
        expect(lines.size).to eq(users.size + 1)
        expect(lines.first).to include("@")
        expect(lines.last).to include("carol")
      end

      it "highlights the selected match" do
        compose("@")
        lines = menu_ui.send(:typeahead_menu_lines, 80)
        expect(lines[1]).to include("\e[7;1m")
        expect(lines[2]).not_to include("\e[7;1m")
      end

      it "shows a placeholder when nothing matches" do
        compose("@zzz")
        lines = menu_ui.send(:typeahead_menu_lines, 80)
        expect(lines.size).to eq(2)
        expect(lines.last).to include("no users match")
      end
    end

    describe "# channels" do
      it "extracts the trailing query after #" do
        compose("hey #gen")
        expect(menu_ui.send(:typeahead)[:trigger]).to eq("#")
        expect(menu_ui.send(:typeahead)[:query]).to eq("gen")
      end

      it "matches named channels case-insensitively, prefix matches first" do
        compose("#GEN")
        expect(menu_ui.send(:typeahead_matches).map { |m| m[:name] }).to eq(%w[general])
        compose("#r")
        expect(menu_ui.send(:typeahead_matches).map { |m| m[:name] }).to eq(%w[random general secret-plans])
      end

      it "excludes DMs and group DMs" do
        compose("#b")
        expect(menu_ui.send(:typeahead_matches)).to eq([])
        compose("#tea")
        expect(menu_ui.send(:typeahead_matches)).to eq([])
      end

      it "lists named channels for a bare # in alphabetical order" do
        compose("#")
        expect(menu_ui.send(:typeahead_matches).map { |m| m[:name] }).to eq(%w[general random secret-plans])
      end

      it "completes with #label and a trailing space" do
        compose("hey #gene")
        menu_ui.send(:complete_typeahead)
        expect(menu_ui.instance_variable_get(:@compose)).to eq("hey #general ")
      end

      it "inserts the selected channel with Enter and keeps compose open" do
        menu_ui.send(:handle, "i")
        menu_ui.send(:handle, "#")
        menu_ui.send(:handle, "g")
        menu_ui.send(:handle, :enter)
        expect(menu_ui.instance_variable_get(:@compose)).to eq("#general ")
        expect(menu_ui.instance_variable_get(:@mode)).to eq(:compose)
      end

      it "shows a placeholder when nothing matches" do
        compose("#zzz")
        lines = menu_ui.send(:typeahead_menu_lines, 80)
        expect(lines.size).to eq(2)
        expect(lines.last).to include("no channels match")
      end

      it "does not trigger on issue references" do
        compose("fixes issue#123")
        expect(menu_ui.send(:typeahead)).to be_nil
      end

      it "renders the header with the trigger" do
        compose("#gen")
        expect(menu_ui.send(:typeahead_menu_lines, 80).first).to include("#gen")
      end
    end

    describe ": emoji" do
      it "extracts the trailing query after :" do
        compose("hey :ta")
        expect(menu_ui.send(:typeahead)[:trigger]).to eq(":")
        expect(menu_ui.send(:typeahead)[:query]).to eq("ta")
      end

      it "matches case-insensitively, prefix matches first" do
        compose(":FIRE")
        expect(menu_ui.send(:typeahead_matches).map { |m| m[:name] }).to eq(%w[fire])
        compose(":e")
        expect(menu_ui.send(:typeahead_matches).map { |m| m[:name] }).to eq(%w[eyes fire rocket wave white_check_mark])
      end

      it "lists emoji for a bare : capped at the limit" do
        many = emoji_names + Array.new(20) { |i| "custom#{i}" }
        allow(menu_store).to receive(:emoji_names).and_return(many)
        compose(":c")
        expect(menu_ui.send(:typeahead_matches).size).to eq(described_class::TYPEAHEAD_MENU_LIMIT)
      end

      it "completes with :shortcode: and a trailing space" do
        compose("hey :fir")
        menu_ui.send(:complete_typeahead)
        expect(menu_ui.instance_variable_get(:@compose)).to eq("hey :fire: ")
      end

      it "inserts the selected emoji with Enter and keeps compose open" do
        menu_ui.send(:handle, "i")
        menu_ui.send(:handle, ":")
        menu_ui.send(:handle, "t")
        menu_ui.send(:handle, :enter)
        expect(menu_ui.instance_variable_get(:@compose)).to eq(":tada: ")
        expect(menu_ui.instance_variable_get(:@mode)).to eq(:compose)
      end

      it "closes the menu once the closing colon is typed" do
        compose(":tada")
        expect(menu_ui.send(:typeahead_menu_active?)).to be(true)
        compose(":tada:")
        expect(menu_ui.send(:typeahead)).to be_nil
        expect(menu_ui.send(:typeahead_menu_lines, 80)).to eq([])
      end

      it "shows a placeholder when nothing matches" do
        compose(":zzz")
        lines = menu_ui.send(:typeahead_menu_lines, 80)
        expect(lines.size).to eq(2)
        expect(lines.last).to include("no emoji match")
      end

      it "says emoji unavailable when the catalog failed to load" do
        allow(menu_store).to receive(:emoji_names).and_return([])
        allow(menu_store).to receive(:emoji_error).and_return("missing_scope")
        compose(":ta")
        lines = menu_ui.send(:typeahead_menu_lines, 80)
        expect(lines.size).to eq(2)
        expect(lines.last).to include("emoji unavailable")
      end

      it "does not trigger on times" do
        compose("10:30")
        expect(menu_ui.send(:typeahead)).to be_nil
      end
    end

    describe "shared behavior" do
      it "uses the last token's trigger" do
        compose("hey @bob #gen")
        expect(menu_ui.send(:typeahead)[:trigger]).to eq("#")
        expect(menu_ui.send(:typeahead)[:query]).to eq("gen")
      end

      it "completing replaces only the trigger token" do
        compose("see #gen and @bo")
        menu_ui.send(:complete_typeahead)
        expect(menu_ui.instance_variable_get(:@compose)).to eq("see #gen and @bob ")
      end

      it "shrinks the body but keeps the frame height invariant" do
        compose("#")
        frame = menu_ui.send(:build_frame, 24, 80)
        expect(frame.size).to eq(24)
        expect(frame.last).to be_a(String)
      end

      it "renders no menu lines outside the typeahead" do
        compose("plain text")
        expect(menu_ui.send(:typeahead_menu_lines, 80)).to eq([])
        frame = menu_ui.send(:build_frame, 24, 80)
        expect(frame.size).to eq(24)
      end

      it "renders no menu lines once compose mode is left" do
        compose("#")
        expect(menu_ui.send(:typeahead_menu_lines, 80)).not_to be_empty
        menu_ui.instance_variable_set(:@mode, :list)
        expect(menu_ui.send(:typeahead_menu_lines, 80)).to eq([])
        frame = menu_ui.send(:build_frame, 24, 80)
        expect(frame.size).to eq(24)
      end

      it "clears the menu from the frame when esc exits compose" do
        menu_ui.send(:handle, "i")
        menu_ui.send(:handle, ":")
        expect(menu_ui.send(:build_frame, 24, 80).size).to eq(24)
        menu_ui.send(:handle, :esc)
        expect(menu_ui.instance_variable_get(:@mode)).to eq(:list)
        expect(menu_ui.instance_variable_get(:@compose)).to eq(":")
        expect(menu_ui.send(:typeahead_menu_lines, 80)).to eq([])
      end
    end
  end
end
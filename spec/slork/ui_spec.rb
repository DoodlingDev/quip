# frozen_string_literal: true

require "slork/ui"

RSpec.describe Slork::UI do
  subject(:ui) { described_class.new(client: double("client"), store: store, me: me) }
  let(:me) { { "user" => "aji", "team" => "thoughtbot" } }
  let(:store) { instance_double(Slork::Store, channels: [], history: {}) }

  describe "#title_line" do
    it "shows user and team" do
      expect(ui.send(:title_line)).to include("aji @ thoughtbot")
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

    it "appends reaction names and counts" do
      out = lines_for(text: "yo", reactions: { "tada" => 2, "pirate-ralph" => 1 })
      expect(out.join).to include(":tada: 2", ":pirate-ralph: 1")
    end

    it "adds no suffix without reactions" do
      expect(lines_for(text: "yo", reactions: {})).to eq(lines_for(text: "yo"))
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
    let(:channel) { Slork::Store::Channel.new(id: "C1", kind: "public", label: "general") }
    let(:store) do
      instance_double(
        Slork::Store,
        channels: [channel],
        cached?: true,
        history: [
          { ts: "1.0", user: "U1", author: "Alice", text: "hi", subtype: nil },
        ]
      )
    end

    it "renders cached messages" do
      out = ui.send(:channel_lines, 10, 60)
      expect(out.join).to include("Alice", "hi")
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
    let(:channel) { Slork::Store::Channel.new(id: "C1", kind: "public", label: "general") }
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
      instance_double(
        Slork::Store,
        channels: [channel],
        cached?: true,
        history: history,
        thread: thread_msgs
      )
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
      expect(ui.send(:thread_suffix, reply_count: 3)).to eq("  ↳ 3 replies")
      expect(ui.send(:thread_suffix, reply_count: 1)).to eq("  ↳ 1 reply")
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
      channel = Slork::Store::Channel.new(id: "C1", kind: "public", label: "general")
      msgs = (1..5).map { |i| { ts: "#{i}.0", user: "U1", author: "A", text: "m#{i}", subtype: nil } }
      store = instance_double(Slork::Store, channels: [channel], cached?: true, history: msgs)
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
      (1..5).map { |i| Slork::Store::Channel.new(id: "C#{i}", kind: "public", label: "c#{i}") }
    end
    let(:store) { instance_double(Slork::Store, channels: channels, cached?: false) }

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
end
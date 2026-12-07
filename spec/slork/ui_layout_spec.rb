# frozen_string_literal: true

require "slork/ui"
require "slork/store"

RSpec.describe Slork::UI do
  subject(:ui) { described_class.new(client: client, store: store, me: me) }
  let(:me) { { "user" => "aji", "team" => "thoughtbot" } }
  let(:client) { double("client") }
  let(:channel) { Slork::Store::Channel.new(id: "C1", kind: "public", label: "general") }

  class LayoutStore
    attr_reader :uncached, :refreshed, :refreshed_threads

    def initialize(channels: [], history: {}, thread: [], unread: {})
      @channels = channels
      @history = history
      @thread = thread
      @unread = unread
      @uncached = []
      @refreshed = []
      @refreshed_threads = []
    end

    def filter(query)
      q = query.to_s.strip.downcase
      @channels.select { |c| q.empty? || c.label.downcase.include?(q) }
    end

    def cached?(id)
      @history.key?(id)
    end

    def history(id)
      @history.fetch(id, [])
    end

    def thread(_channel_id, _ts)
      @thread
    end

    def unread?(id)
      @unread.key?(id)
    end

    def unread_since(id)
      @unread[id]
    end

    def mark_read(id)
      @unread.delete(id)
    end

    def latest_ts(id)
      @history.fetch(id, []).last&.dig(:ts)&.to_f
    end

    def channel_by_id
      @channels.to_h { |c| [c.id, c] }
    end

    def uncache(id)
      @uncached << id
    end

    def refresh(id)
      @refreshed << id
    end

    def refresh_thread(channel_id, ts)
      @refreshed_threads << [channel_id, ts]
    end

    def ingest_event(_event)
      true
    end
  end

  def msg(ts, text, **extra)
    { ts: ts, user: "U1", author: "Alice", text: text, subtype: nil }.merge(extra)
  end

  let(:fifty) { Array.new(50) { |i| msg("100.#{format("%02d", i)}", "line number #{i}") } }
  let(:store) { LayoutStore.new(channels: [channel], history: { "C1" => fifty }) }

  before { ui.instance_variable_set(:@visible, [channel]) }

  describe "#scroll_window" do
    it "shows the newest lines at scroll zero" do
      out = ui.send(:scroll_window, fifty, 10, 60).join
      expect(out).to include("line number 49")
      expect(out).not_to include("line number 0\n")
    end

    it "clamps scroll into range" do
      ui.instance_variable_set(:@scroll, 999)
      out = ui.send(:scroll_window, fifty, 10, 60).join
      expect(ui.instance_variable_get(:@scroll)).to eq(41)
      expect(out).to include("line number 0")

      ui.instance_variable_set(:@scroll, -5)
      ui.send(:scroll_window, fifty, 10, 60)
      expect(ui.instance_variable_get(:@scroll)).to eq(0)
    end

    it "reveals older lines as scroll grows" do
      ui.instance_variable_set(:@scroll, 30)
      out = ui.send(:scroll_window, fifty, 10, 60).join
      expect(out).not_to include("line number 49")
      expect(out).to include("line number 19")
    end
  end

  describe "#windowed_entries" do
    let(:entries) do
      Array.new(10) do |i|
        { kind: :channel, channel: Slork::Store::Channel.new(id: "C#{i}", kind: "public", label: "ch#{i}") }
      end
    end

    it "returns an empty window for zero height" do
      expect(ui.send(:windowed_entries, entries, 0, 0)).to eq([])
    end

    it "starts at the top and follows the selection down" do
      window = ui.send(:windowed_entries, entries, 4, 5)
      expect(window.map { |e| e[:channel].id }).to eq(%w[C2 C3 C4 C5])

      window = ui.send(:windowed_entries, entries, 4, 9)
      expect(window.map { |e| e[:channel].id }).to eq(%w[C6 C7 C8 C9])
    end

    it "follows the selection back up" do
      ui.send(:windowed_entries, entries, 4, 9)
      window = ui.send(:windowed_entries, entries, 4, 1)
      expect(window.map { |e| e[:channel].id }).to eq(%w[C1 C2 C3 C4])
    end
  end

  describe "#move_msg_cursor with #ensure_cursor_visible" do
    before do
      allow(ui).to receive(:size).and_return([24, 100])
      ui.instance_variable_set(:@focus, :messages)
      ui.instance_variable_set(:@msg_cursor, 49)
    end

    it "scrolls up when the cursor moves to the oldest message" do
      ui.send(:move_msg_cursor, -49)
      expect(ui.instance_variable_get(:@msg_cursor)).to eq(0)
      expect(ui.instance_variable_get(:@scroll)).to be > 0
      expect(ui.send(:pane_message_lines, 20, 67).join).to include("line number 0")
    end

    it "scrolls back down when the cursor returns to the newest" do
      ui.send(:move_msg_cursor, -49)
      ui.send(:move_msg_cursor, 49)
      expect(ui.instance_variable_get(:@msg_cursor)).to eq(49)
      expect(ui.send(:pane_message_lines, 20, 67).join).to include("line number 49")
    end

    it "clamps at both ends" do
      ui.send(:move_msg_cursor, -1000)
      expect(ui.instance_variable_get(:@msg_cursor)).to eq(0)
      ui.send(:move_msg_cursor, 1000)
      expect(ui.instance_variable_get(:@msg_cursor)).to eq(49)
    end
  end

  describe "#sort_unread_first" do
    it "puts unread channels first, newest unread before older" do
      a = Slork::Store::Channel.new(id: "A", kind: "public", label: "a")
      b = Slork::Store::Channel.new(id: "B", kind: "public", label: "b")
      c = Slork::Store::Channel.new(id: "C", kind: "public", label: "c")
      unread_store = LayoutStore.new(channels: [a, b, c], unread: { "A" => 5.0, "C" => 9.0 })
      ui2 = described_class.new(client: client, store: unread_store, me: me)
      expect(ui2.send(:sort_unread_first, [a, b, c]).map(&:id)).to eq(%w[C A B])
    end
  end

  describe "#reload_channel" do
    it "uncaches the channel, clears errors, and reports" do
      ui.instance_variable_get(:@fetch_errors)["C1"] = "boom"
      ui.send(:reload_channel)
      expect(store.uncached).to eq(["C1"])
      expect(ui.instance_variable_get(:@fetch_errors)).to be_empty
      expect(ui.instance_variable_get(:@status)).to eq(["reloading general", false])
    end
  end

  describe "#send_compose" do
    before do
      allow(ui).to receive(:render)
      ui.instance_variable_set(:@mode, :compose)
      ui.instance_variable_set(:@compose, "  hello world  ")
    end

    it "posts stripped text and refreshes the channel" do
      expect(client).to receive(:post).with(channel: "C1", text: "hello world", thread_ts: nil)
      ui.send(:send_compose)
      expect(store.refreshed).to eq(["C1"])
      expect(ui.instance_variable_get(:@status)).to eq(["posted to general", false])
      expect(ui.instance_variable_get(:@mode)).to eq(:list)
    end

    it "reports failures without raising" do
      allow(client).to receive(:post).and_raise("nope")
      ui.send(:send_compose)
      expect(ui.instance_variable_get(:@status)).to eq(["post failed: nope", true])
    end

    it "does not post blank messages" do
      ui.instance_variable_set(:@compose, "   ")
      expect(client).not_to receive(:post)
      ui.send(:send_compose)
      expect(ui.instance_variable_get(:@mode)).to eq(:list)
    end
  end

  describe "frame invariants" do
    def check_frame(rows: 24, cols: 100)
      allow(ui).to receive(:size).and_return([rows, cols])
      frame = ui.send(:build_frame, rows, cols)
      expect(frame.size).to eq(rows)
      frame.each do |line|
        expect(ui.send(:visible_width, line)).to be <= cols
        expect(line).not_to include("\e[\e[")
        expect(line).not_to include(Slork::Store::CODE_START, Slork::Store::CODE_END)
      end
      frame
    end

    it "holds with no channel selected" do
      ui.instance_variable_set(:@visible, [])
      frame = check_frame
      expect(frame.join).to include("no channel")
    end

    it "holds for a normal channel view" do
      check_frame
    end

    it "holds with message focus and the gutter" do
      ui.instance_variable_set(:@focus, :messages)
      ui.instance_variable_set(:@msg_cursor, 49)
      frame = check_frame
      expect(frame.join).to include("msg 50/50")
    end

    it "holds for a filter with no matches" do
      ui.instance_variable_set(:@filter, "zzz")
      ui.instance_variable_set(:@visible, [])
      frame = check_frame
      expect(frame.join).to include("no matches")
    end

    it "holds in thread mode" do
      thread_store = LayoutStore.new(
        channels: [channel],
        history: { "C1" => [msg("1.0", "parent")] },
        thread: [msg("1.0", "parent"), msg("2.0", "reply")]
      )
      ui2 = described_class.new(client: client, store: thread_store, me: me)
      ui2.instance_variable_set(:@visible, [channel])
      ui2.instance_variable_set(:@mode, :thread)
      ui2.instance_variable_set(:@thread, { channel_id: "C1", ts: "1.0" })
      allow(ui2).to receive(:size).and_return([24, 100])
      frame = ui2.send(:build_frame, 24, 100)
      expect(frame.size).to eq(24)
      expect(frame.join).to include("reply")
    end

    it "holds in link picker mode" do
      link_store = LayoutStore.new(
        channels: [channel],
        history: {
          "C1" => [
            msg("1.0", "see <https://example.com|docs>", links: [
                  { url: "https://example.com", label: "docs" },
                  { url: "https://x.co", label: "https://x.co" },
                ]),
          ],
        }
      )
      ui2 = described_class.new(client: client, store: link_store, me: me)
      ui2.instance_variable_set(:@visible, [channel])
      ui2.instance_variable_set(:@focus, :messages)
      ui2.instance_variable_set(:@msg_cursor, 0)
      ui2.send(:open_links)
      allow(ui2).to receive(:size).and_return([24, 100])
      frame = ui2.send(:build_frame, 24, 100)
      expect(frame.size).to eq(24)
      expect(frame.join).to include("links in this message:")
      frame.each { |l| expect(ui2.send(:visible_width, l)).to be <= 100 }
    end

    it "holds in compose mode with a draft" do
      ui.instance_variable_set(:@mode, :compose)
      ui.instance_variable_set(:@compose, "a draft in progress")
      check_frame
    end

    it "holds in prompt mode" do
      ui.instance_variable_set(:@mode, :prompt)
      ui.instance_variable_set(:@prompt_action, :pin)
      ui.instance_variable_set(:@prompt_input, "team")
      frame = check_frame
      expect(frame.join).to include("pin to group")
    end

    it "holds for an empty channel" do
      empty_store = LayoutStore.new(channels: [channel], history: { "C1" => [] })
      ui2 = described_class.new(client: client, store: empty_store, me: me)
      ui2.instance_variable_set(:@visible, [channel])
      allow(ui2).to receive(:size).and_return([24, 100])
      frame = ui2.send(:build_frame, 24, 100)
      expect(frame.join).to include("no messages yet")
      expect(frame.size).to eq(24)
    end

    it "holds when the channel failed to load" do
      ui.instance_variable_get(:@fetch_errors)["C1"] = "boom"
      frame = check_frame
      expect(frame.join).to include("failed to load: boom")
    end

    it "holds with unbreakably long tokens" do
      long_store = LayoutStore.new(
        channels: [channel],
        history: { "C1" => [msg("1.0", "x" * 300), msg("2.0", "https://example.com/" + "y" * 200)] }
      )
      ui2 = described_class.new(client: client, store: long_store, me: me)
      ui2.instance_variable_set(:@visible, [channel])
      allow(ui2).to receive(:size).and_return([24, 60])
      frame = ui2.send(:build_frame, 24, 60)
      frame.each { |l| expect(ui2.send(:visible_width, l)).to be <= 60 }
      expect(frame.size).to eq(24)
    end

    it "holds on a tiny terminal" do
      check_frame(rows: 10, cols: 50)
    end
  end

  describe "#sidebar_lines" do
    it "highlights the selected channel and counts entries" do
      lines = ui.send(:sidebar_lines, 20)
      expect(lines.first).to include("channels (1)")
      expect(lines.join).to include("\e[7;1m")
    end

    it "shows the filter in the header while filtering" do
      ui.instance_variable_set(:@filter, "gen")
      expect(ui.send(:sidebar_lines, 20).first).to include("filter: gen")
    end
  end

  describe "#status_line and cursor helpers" do
    it "renders success and error statuses" do
      ui.instance_variable_set(:@status, ["posted", false])
      expect(ui.send(:status_line)).to include("✓ posted", "\e[32m")
      ui.instance_variable_set(:@status, ["broke", true])
      expect(ui.send(:status_line)).to include("✗ broke", "\e[31m")
      ui.instance_variable_set(:@status, nil)
      expect(ui.send(:status_line)).to eq("")
    end

    it "hides the cursor outside input modes" do
      ui.instance_variable_set(:@mode, :list)
      expect(ui.send(:cursor_escape, 24)).to eq("\e[?25l")
      ui.instance_variable_set(:@mode, :compose)
      ui.instance_variable_set(:@compose, "ab")
      expect(ui.send(:cursor_escape, 24)).to eq("\e[23;5H\e[?25h")
    end
  end
end
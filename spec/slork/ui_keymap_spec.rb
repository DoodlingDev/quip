# frozen_string_literal: true

require "slork/ui"
require "slork/store"

RSpec.describe Slork::UI do
  subject(:ui) { described_class.new(client: client, store: store, me: me) }
  let(:me) { { "user" => "aji", "team" => "thoughtbot" } }
  let(:client) { double("client") }
  let(:channel) { Slork::Store::Channel.new(id: "C1", kind: "public", label: "general") }
  let(:store) do
    inst = instance_double(
      Slork::Store,
      channels: [channel],
      history: [],
      cached?: true,
      unread?: false,
      unread_since: nil
    )
    allow(inst).to receive(:filter).and_return([channel])
    allow(inst).to receive(:mark_read)
    allow(inst).to receive(:latest_ts).and_return(nil)
    inst
  end

  class FakeInput
    def initialize(seq)
      @seq = seq.chars
    end

    def getch
      @seq.shift
    end

    def wait_readable(_)
      true
    end
  end

  def feed(seq, readable: true)
    stdin = FakeInput.new(seq)
    allow($stdin).to receive(:getch) { stdin.getch }
    allow($stdin).to receive(:wait_readable) { readable }
  end

  def mode
    ui.instance_variable_get(:@mode)
  end

  describe "#read_key" do
    {
      "\r" => :enter,
      "\n" => :enter,
      "\t" => :tab,
      "\x7f" => :backspace,
      "\x03" => :quit,
      "\e[A" => :up,
      "\e[B" => :down,
      "\e[C" => :right,
      "\e[D" => :left,
      "\e[5~" => :pageup,
      "\e[6~" => :pagedown,
      "\e[H" => :home,
      "\e[F" => :end,
      "a" => "a",
      "Z" => "Z",
      "/" => "/",
    }.each do |input, expected|
      it "maps #{input.inspect} to #{expected.inspect}" do
        feed(input)
        expect(ui.send(:read_key)).to eq(expected)
      end
    end

    it "maps a lone escape with no following bytes to :esc" do
      feed("\e", readable: false)
      expect(ui.send(:read_key)).to eq(:esc)
    end
  end

  describe "#printable?" do
    it "accepts short printable strings" do
      expect(ui.send(:printable?, "a")).to be(true)
      expect(ui.send(:printable?, "ab 1?")).to be(true)
    end

    it "rejects empty, control, and overlong keys" do
      expect(ui.send(:printable?, "")).to be(false)
      expect(ui.send(:printable?, "\x01")).to be(false)
      expect(ui.send(:printable?, "123456789")).to be(false)
      expect(ui.send(:printable?, :enter)).to be(false)
    end
  end

  describe "compose mode keys" do
    before do
      ui.instance_variable_set(:@mode, :compose)
      allow(ui).to receive(:send_compose)
    end

    it "appends printable characters and backspaces" do
      ui.send(:compose_key, "h")
      ui.send(:compose_key, "i")
      ui.send(:compose_key, :backspace)
      expect(ui.instance_variable_get(:@compose)).to eq("h")
    end

    it "ignores non-printable keys other than enter, esc, backspace" do
      ui.send(:compose_key, :up)
      expect(ui.instance_variable_get(:@compose)).to eq("")
    end

    it "cancels with esc" do
      ui.send(:compose_key, :esc)
      expect(mode).to eq(:list)
    end

    it "sends with enter" do
      ui.send(:compose_key, :enter)
      expect(ui).to have_received(:send_compose)
    end
  end

  describe "filter mode keys" do
    it "types and applies the filter live" do
      ui.instance_variable_set(:@mode, :filter)
      ui.send(:filter_key, "g")
      expect(ui.instance_variable_get(:@filter)).to eq("g")
      expect(store).to have_received(:filter).with("g")
    end

    it "backspace shrinks the filter and re-applies" do
      ui.instance_variable_set(:@mode, :filter)
      ui.instance_variable_set(:@filter, "ge")
      ui.send(:filter_key, :backspace)
      expect(ui.instance_variable_get(:@filter)).to eq("g")
      expect(store).to have_received(:filter).with("g")
    end

    it "esc clears the filter and returns to the list" do
      ui.instance_variable_set(:@mode, :filter)
      ui.instance_variable_set(:@filter, "gen")
      ui.send(:filter_key, :esc)
      expect(ui.instance_variable_get(:@filter)).to eq("")
      expect(mode).to eq(:list)
    end

    it "enter keeps the filter and returns to the list" do
      ui.instance_variable_set(:@mode, :filter)
      ui.instance_variable_set(:@filter, "gen")
      ui.send(:filter_key, :enter)
      expect(ui.instance_variable_get(:@filter)).to eq("gen")
      expect(mode).to eq(:list)
    end
  end

  describe "prompt mode keys" do
    before { allow(ui).to receive(:confirm_prompt) }

    it "edits the prompt input" do
      ui.instance_variable_set(:@mode, :prompt)
      ui.send(:prompt_key, "t")
      ui.send(:prompt_key, "e")
      ui.send(:prompt_key, :backspace)
      expect(ui.instance_variable_get(:@prompt_input)).to eq("t")
    end

    it "cancels with esc" do
      ui.instance_variable_set(:@mode, :prompt)
      ui.send(:prompt_key, :esc)
      expect(mode).to eq(:list)
    end

    it "confirms with enter" do
      ui.instance_variable_set(:@mode, :prompt)
      ui.send(:prompt_key, :enter)
      expect(ui).to have_received(:confirm_prompt)
    end
  end

  describe "thread mode keys" do
    before do
      ui.instance_variable_set(:@mode, :thread)
      ui.instance_variable_set(:@thread, { channel_id: "C1", ts: "1.0" })
    end

    it "scrolls with page keys" do
      ui.send(:thread_key, :pageup)
      expect(ui.instance_variable_get(:@scroll)).to be > 0
      ui.send(:thread_key, :pagedown)
      expect(ui.instance_variable_get(:@scroll)).to eq(0)
      ui.send(:thread_key, :home)
      expect(ui.instance_variable_get(:@scroll)).to eq(100_000)
      ui.send(:thread_key, :end)
      expect(ui.instance_variable_get(:@scroll)).to eq(0)
    end

    it "closes with esc and q" do
      ui.send(:thread_key, :esc)
      expect(mode).to eq(:list)
      expect(ui.instance_variable_get(:@thread)).to be_nil

      ui.instance_variable_set(:@mode, :thread)
      ui.instance_variable_set(:@thread, { channel_id: "C1", ts: "1.0" })
      ui.send(:thread_key, "q")
      expect(mode).to eq(:list)
    end

    it "starts a thread reply with i and enter" do
      ui.send(:thread_key, "i")
      expect(mode).to eq(:compose)
      expect(ui.instance_variable_get(:@compose_in_thread)).to be(true)
    end
  end

  describe "list mode keys" do
    before { ui.instance_variable_set(:@visible, [channel]) }

    it "quits with q and ctrl-d" do
      ui.send(:list_key, "q")
      expect(ui.instance_variable_get(:@running)).to be(false)

      ui.instance_variable_set(:@running, true)
      ui.send(:list_key, "\x04")
      expect(ui.instance_variable_get(:@running)).to be(false)
    end

    it "esc unfocuses the message pane" do
      ui.instance_variable_set(:@focus, :messages)
      ui.instance_variable_set(:@msg_cursor, 2)
      ui.send(:list_key, :esc)
      expect(ui.instance_variable_get(:@focus)).to eq(:sidebar)
      expect(ui.instance_variable_get(:@msg_cursor)).to be_nil
    end

    it "A toggles the sidebar mode" do
      before = ui.instance_variable_get(:@sidebar_mode)
      ui.send(:list_key, "A")
      expect(ui.instance_variable_get(:@sidebar_mode)).not_to eq(before)
    end

    it "/ enters filter mode with a cleared buffer" do
      ui.instance_variable_set(:@filter, "old query")
      ui.send(:list_key, "/")
      expect(ui.instance_variable_get(:@filter)).to eq("")
      expect(mode).to eq(:filter)
    end

    it "i starts compose" do
      ui.send(:list_key, "i")
      expect(mode).to eq(:compose)
    end

    it "clears any previous status on the next key" do
      ui.instance_variable_set(:@status, ["stale", false])
      ui.send(:list_key, "j")
      expect(ui.instance_variable_get(:@status)).to be_nil
    end
  end

  describe "#toggle_focus and #move_focus" do
    let(:history) do
      Array.new(3) { |i| { ts: "1.#{i}", user: "U1", author: "Alice", text: "m#{i}", subtype: nil } }
    end

    before do
      allow(store).to receive(:history).and_return(history)
      ui.instance_variable_set(:@visible, [channel])
    end

    it "focus switches put the cursor on the newest message and back" do
      ui.send(:toggle_focus)
      expect(ui.instance_variable_get(:@focus)).to eq(:messages)
      expect(ui.instance_variable_get(:@msg_cursor)).to eq(2)

      ui.send(:toggle_focus)
      expect(ui.instance_variable_get(:@focus)).to eq(:sidebar)
      expect(ui.instance_variable_get(:@msg_cursor)).to be_nil
    end

    it "focus on an empty channel leaves no cursor" do
      allow(store).to receive(:history).and_return([])
      ui.send(:toggle_focus)
      expect(ui.instance_variable_get(:@msg_cursor)).to be_nil
    end

    it "move_focus routes by focus area" do
      ui.send(:move_focus, 1)
      expect(ui.instance_variable_get(:@selected)).to eq(0)

      ui.send(:toggle_focus)
      ui.send(:move_focus, -1)
      expect(ui.instance_variable_get(:@msg_cursor)).to eq(1)
    end

    it "selection clamps at both ends and resets scroll" do
      ui.instance_variable_set(:@scroll, 5)
      ui.send(:move_focus, -10)
      expect(ui.instance_variable_get(:@selected)).to eq(0)
      expect(ui.instance_variable_get(:@scroll)).to eq(0)
    end
  end
end
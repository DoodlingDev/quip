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
      out = ui.send(:visible_message_lines, 10, 60)
      expect(out.join).to include("Alice", "hi")
    end

    it "shows loading when the channel is not cached" do
      allow(store).to receive(:cached?).and_return(false)
      expect(ui.send(:visible_message_lines, 10, 60).first).to include("loading")
    end

    it "shows the error when a fetch failed" do
      ui.instance_variable_set(:@fetch_errors, { "C1" => "boom" })
      expect(ui.send(:visible_message_lines, 10, 60).first).to include("failed to load", "boom")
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
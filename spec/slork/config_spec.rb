# frozen_string_literal: true

require "slork/config"
require "slork/store"
require "tmpdir"

RSpec.describe Slork::Config do
  def channel(id:, label:)
    Slork::Store::Channel.new(id: id, kind: "public", label: label)
  end

  let(:by_id) do
    [channel(id: "C1", label: "general"), channel(id: "C2", label: "random")].to_h { |c| [c.id, c] }
  end

  describe "pinning" do
    subject(:config) { described_class.new }

    it "pins ungrouped by default" do
      config.pin("C1")
      expect(config.pinned?("C1")).to be(true)
      expect(config.ungrouped).to eq(%w[C1])
      expect(config.group_name_for("C1")).to be_nil
    end

    it "pins into a named group, creating it" do
      config.pin("C1", "Team")
      expect(config.groups).to eq([{ "name" => "Team", "channels" => %w[C1] }])
      expect(config.group_name_for("C1")).to eq("Team")
    end

    it "reuses an existing group case-insensitively" do
      config.pin("C1", "Team")
      config.pin("C2", "team")
      expect(config.groups.size).to eq(1)
      expect(config.groups.first["channels"]).to eq(%w[C1 C2])
    end

    it "moves a channel between groups on regroup" do
      config.pin("C1", "Team")
      config.regroup("C1", "Ops")
      expect(config.group_name_for("C1")).to eq("Ops")
      expect(config.groups.map { |g| g["name"] }).to eq(%w[Ops])
    end

    it "regroup with nil ungroups" do
      config.pin("C1", "Team")
      config.regroup("C1", nil)
      expect(config.ungrouped).to eq(%w[C1])
      expect(config.groups).to be_empty
    end

    it "unpins from anywhere" do
      config.pin("C1", "Team")
      config.unpin("C1")
      expect(config.pinned?("C1")).to be(false)
    end

    it "lists pinned ids ungrouped first" do
      config.pin("C2")
      config.pin("C1", "Team")
      expect(config.pinned_ids).to eq(%w[C2 C1])
    end
  end

  describe "#resolve" do
    subject(:config) { described_class.new }

    it "resolves ids, #names, @names, bare names" do
      expect(config.resolve("C1", by_id).label).to eq("general")
      expect(config.resolve("#general", by_id).id).to eq("C1")
      expect(config.resolve("@GENERAL", by_id).id).to eq("C1")
      expect(config.resolve("random", by_id).id).to eq("C2")
    end

    it "returns nil for unknown entries" do
      expect(config.resolve("nope", by_id)).to be_nil
      expect(config.resolve(nil, by_id)).to be_nil
    end
  end

  describe "persistence" do
    it "round-trips through YAML" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "config.yml")
        config = described_class.new(groups: [{ "name" => "Team", "channels" => %w[C1 C2] }], channels: ["D1"])
        config.save(path)

        loaded = described_class.load(path)
        expect(loaded.groups).to eq([{ "name" => "Team", "channels" => %w[C1 C2] }])
        expect(loaded.ungrouped).to eq(%w[D1])
      end
    end

    it "starts fresh when the file is missing" do
      Dir.mktmpdir do |dir|
        config = described_class.load(File.join(dir, "nope.yml"))
        expect(config.groups).to be_empty
        expect(config.ungrouped).to be_empty
      end
    end
  end
end

RSpec.describe Slork::State do
  describe "#mark" do
    subject(:state) { described_class.new("C1" => "1.0") }

    it "reports changes only when the value differs" do
      expect(state.mark("C1", "1.0")).to be(false)
      expect(state.mark("C1", "2.0")).to be(true)
      expect(state.seen("C1")).to eq("2.0")
    end
  end

  describe "persistence" do
    it "round-trips through YAML" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "state.yml")
        described_class.new("C1" => "1.0").save(path)

        expect(described_class.load(path).seen("C1")).to eq("1.0")
      end
    end

    it "starts fresh when the file is missing" do
      Dir.mktmpdir do |dir|
        expect(described_class.load(File.join(dir, "nope.yml")).last_seen).to eq({})
      end
    end
  end
end
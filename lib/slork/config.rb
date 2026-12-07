# frozen_string_literal: true

require "yaml"
require "fileutils"

module Slork
  # User-editable channel sidebar definition: pinned channels, optionally
  # organized into named groups. Entries may be channel ids or names
  # ("general", "#random", "@adrienne") — names are resolved at load time.
  class Config
    attr_reader :groups, :ungrouped

    def self.path_for
      ENV["SLORK_CONFIG"].to_s.empty? ? File.expand_path("~/.config/slork/config.yml") : ENV["SLORK_CONFIG"]
    end

    def self.load(path = path_for)
      data = File.exist?(path) ? (YAML.safe_load(File.read(path)) || {}) : {}
      groups = Array(data["groups"]).filter_map do |g|
        next nil unless g.is_a?(Hash) && g["name"]

        { "name" => g["name"].to_s, "channels" => Array(g["channels"]).map(&:to_s) }
      end
      new(groups: groups, channels: Array(data["channels"]).map(&:to_s))
    rescue StandardError => e
      warn "slork: config load failed (#{e.message}); starting fresh"
      new
    end

    def initialize(groups: [], channels: [])
      @groups = groups
      @ungrouped = channels
    end

    def save(path = self.class.path_for)
      data = {}
      data["channels"] = @ungrouped unless @ungrouped.empty?
      data["groups"] = @groups unless @groups.empty?
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, YAML.dump(data))
    end

    def pinned_ids
      @ungrouped + @groups.flat_map { |g| g["channels"] }
    end

    def pinned?(id)
      pinned_ids.include?(id)
    end

    def pin(id, group_name = nil)
      unpin(id)
      if group_name.to_s.strip.empty?
        @ungrouped << id
      else
        find_or_create_group(group_name.strip)["channels"] << id
      end
      self
    end

    def unpin(id)
      @ungrouped.delete(id)
      @groups.each { |g| g["channels"].delete(id) }
      @groups.reject! { |g| g["channels"].empty? }
      self
    end

    def regroup(id, group_name)
      pin(id, group_name)
    end

    def group_name_for(id)
      group = @groups.find { |g| g["channels"].include?(id) }
      group && group["name"]
    end

    def resolve(entry, by_id)
      return nil if entry.nil?

      s = entry.to_s
      channel = by_id[s]
      return channel if channel

      key = s.sub(/\A[#@]/, "").downcase
      by_id.values.find { |c| c.label.downcase == key }
    end

    private

    def find_or_create_group(name)
      @groups.find { |g| g["name"].casecmp?(name) } || @groups.push({ "name" => name, "channels" => [] }).last
    end
  end

  # App-managed read state: last message ts seen per channel.
  class State
    attr_reader :last_seen

    def self.path_for
      ENV["SLORK_STATE"].to_s.empty? ? File.expand_path("~/.local/state/slork/state.yml") : ENV["SLORK_STATE"]
    end

    def self.load(path = path_for)
      data = File.exist?(path) ? (YAML.safe_load(File.read(path)) || {}) : {}
      seen = data["last_seen"] || {}
      new(seen.is_a?(Hash) ? seen.transform_keys(&:to_s).transform_values(&:to_s) : {})
    rescue StandardError
      new
    end

    def initialize(last_seen = {})
      @last_seen = last_seen
      @mutex = Mutex.new
    end

    def seen(id)
      @mutex.synchronize { @last_seen[id] }
    end

    def mark(id, ts)
      @mutex.synchronize do
        return false if @last_seen[id] == ts

        @last_seen[id] = ts
        true
      end
    end

    def save(path = self.class.path_for)
      @mutex.synchronize do
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, YAML.dump({ "last_seen" => @last_seen }))
      end
    end
  end
end
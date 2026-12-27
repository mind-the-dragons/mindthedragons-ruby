# frozen_string_literal: true

module MindTheDragons
  # Where a server remembers which switches are on between one start and the next: a folder of
  # ours in the cache folder of the computer it runs on. The Hatchlings for the other languages
  # use the same folder and the same file, so they read each other's.
  module Memory
    @folder = :unset

    class << self
      # A folder to use in the place of the computer's cache folder. nil turns remembering off.
      attr_writer :folder

      # The folder the switches are remembered in, or nil when the computer has none.
      def folder
        return @folder unless @folder == :unset

        base =
          if Gem.win_platform?
            ENV["LOCALAPPDATA"]
          elsif RUBY_PLATFORM.include?("darwin")
            File.join(Dir.home, "Library", "Caches")
          else
            cache = ENV["XDG_CACHE_HOME"]
            cache.nil? || cache.empty? ? File.join(Dir.home, ".cache") : cache
          end
        base && !base.empty? && File.absolute_path?(base) ? File.join(base, "mindthedragons") : nil
      rescue StandardError
        nil
      end
    end
  end
end

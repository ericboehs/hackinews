# frozen_string_literal: true

require './app'

# Fetches and caches Hacker News items
class Worker
  class FetchFailed < StandardError; end

  def self.interval
    value = Integer ENV.fetch('WORKER_INTERVAL', '300')
    raise ArgumentError, 'WORKER_INTERVAL must be positive' unless value.positive?

    value
  end

  def self.max_backoff
    value = Integer ENV.fetch('WORKER_MAX_BACKOFF', '1800')
    raise ArgumentError, 'WORKER_MAX_BACKOFF must be positive' unless value.positive?

    value
  end

  def self.backoff_for(failures)
    return interval if failures <= 0

    delay = interval * (2**[failures - 1, 30].min)
    [delay, max_backoff].min
  end

  def self.run
    App.logger.info 'Fetching top stories...'
    fetched = Item.top_stories
    if fetched.nil?
      App.logger.error 'Skipped finish: top stories fetch failed'
      raise FetchFailed, 'top story IDs unavailable'
    elsif fetched.empty?
      App.logger.error 'Done fetching top stories: none persisted'
      raise FetchFailed, 'no top stories persisted'
    else
      App.logger.info "Done fetching top stories (#{fetched.size})"
    end

    # Refresh what HN says changed, then re-check a slice of the cache the feed
    # may have missed, then pull in comments we still do not have. Discovering a
    # new reply depends on its parent's kids list being current, which is why
    # both refresh passes run before backfill.
    Item.sync_updates
    Item.reconcile

    story_ids = fetched.pluck :id
    added = Item.backfill story_ids
    App.logger.info "Backfilled #{added} new comments"

    Item.prune story_ids
  end

  # Stays alive across transient HN outages with capped exponential backoff
  # rather than exiting; letting the container stop exposes local-only Swarm
  # images to nightly Docker prune, while /health already signals staleness.
  def self.start
    failures = 0
    loop do
      begin
        run
        failures = 0
        delay = interval
      rescue Interrupt, SignalException
        raise
      rescue StandardError => e
        failures += 1
        delay = backoff_for(failures)
        App.logger.error "Worker run failed (#{failures} consecutive, #{e.class}): #{e}; " \
                         "retrying in #{delay}s\n#{Array(e.backtrace).join("\n")}"
      end
      sleep delay
    end
  end
end

Worker.start if $PROGRAM_NAME == __FILE__

# frozen_string_literal: true

module MindTheDragons
  # Runs the Hatchling's work on one thread of its own, so that a server's calls never wait for it.
  class Worker
    # At most this many pieces of work wait for the Hatchling's thread, and at most this many bytes
    # of requests and answers with them. Past that, new ones are dropped.
    MAX_WAITING_WORK = 2000
    MAX_WAITING_BYTES = 32 * 1024 * 1024

    def initialize
      @work = []
      @waiting_bytes = 0
      @to_send = {}
      @lock = Mutex.new
      @wake = ConditionVariable.new
      @idle = ConditionVariable.new
      @busy = false
      @thread = nil
      @pid = nil
      @at_exit = false
    end

    # Hands over a piece of work. "size" is how many bytes it holds on to. Fast, and never raises.
    def submit(size = 0, &work)
      @lock.synchronize do
        start
        return if @work.length >= MAX_WAITING_WORK || @waiting_bytes + size > MAX_WAITING_BYTES

        @work << [work, size]
        @waiting_bytes += size
        @wake.signal
      end
      nil
    rescue StandardError
      nil
    end

    # Has the recorder's list sent once the work that waits is done. Fast, and never raises.
    def send_soon(recorder)
      @lock.synchronize do
        start
        @to_send[recorder.object_id] = recorder
        @wake.signal
      end
      nil
    rescue StandardError
      nil
    end

    # Waits until the work that waits is done and sent, for at most "timeout" seconds.
    def drain(timeout = 5.0)
      limit = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout.to_f
      @lock.synchronize do
        loop do
          return true if @work.empty? && @to_send.empty? && !@busy
          return false if @thread.nil? || !@thread.alive?

          left = limit - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return false if left <= 0

          @idle.wait(@lock, left)
        end
      end
    rescue StandardError
      false
    end

    private

    # Called with the lock held. After a fork, the thread of the first process is not in the new one.
    def start
      return if @thread&.alive? && @pid == Process.pid

      if !@pid.nil? && @pid != Process.pid
        @work.clear
        @waiting_bytes = 0
        @to_send.clear
        @busy = false
      end
      @pid = Process.pid
      @thread = Thread.new { run }
      @thread.name = "mindthedragons"
      @thread.report_on_exception = false
      return if @at_exit

      @at_exit = true
      # What waits when the program ends is given two seconds to go out.
      at_exit { drain(2.0) }
    end

    def run
      loop do
        work = recorder = nil
        size = 0
        @lock.synchronize do
          while @work.empty? && @to_send.empty?
            @busy = false
            @idle.broadcast
            @wake.wait(@lock)
          end
          @busy = true
          work, size = @work.shift
          recorder = @to_send.delete(@to_send.keys.first) if work.nil?
        end
        begin
          if work
            work.call
          elsif recorder
            recorder.flush
          end
        rescue Exception # rubocop:disable Lint/RescueException
          # A problem in our code must never reach the customer's server.
          nil
        end
        @lock.synchronize { @waiting_bytes = [@waiting_bytes - size, 0].max } if size.to_i.positive?
      end
    end
  end

  WORKER = Worker.new
  private_constant :WORKER

  def self.worker
    WORKER
  end

  # Waits until everything the Hatchling has noted is sent, for at most "timeout" seconds.
  #
  # A server does not need it. Use it where the platform stops all work once an answer is out, or
  # at the end of a short program. Returns whether everything was sent in time. Never raises.
  def self.flush(timeout = 5.0)
    worker.drain(timeout)
  end
end

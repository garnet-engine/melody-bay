module MelodyBay
  # Value type exchangeable across a `WorkletPort` between the main fiber and an
  # `AudioWorkletProcessor`.
  alias WorkletMessage = Nil | Bool | Int32 | Int64 | Float32 | Float64 | String | Bytes | Slice(Float32) | Array(Float32) | Hash(String, Float32) | Hash(String, String)

  # Bidirectional non-blocking message port (Crystal adaptation of HTML
  # `MessagePort` for `AudioWorkletNode#port` <-> `AudioWorkletProcessor#port`).
  class WorkletPort
    @inbox : Deque(WorkletMessage)
    @mutex : Mutex
    @peer : WorkletPort? = nil
    @on_message : (WorkletMessage -> Nil)? = nil

    def initialize
      @inbox = Deque(WorkletMessage).new
      @mutex = Mutex.new(:reentrant)
    end

    def self.create_pair : Tuple(WorkletPort, WorkletPort)
      a = new
      b = new
      a.link_peer(b)
      b.link_peer(a)
      {a, b}
    end

    protected def link_peer(peer : WorkletPort) : Nil
      @peer = peer
    end

    # Registers a handler called when messages arrive on this port.
    def on_message(&block : WorkletMessage -> Nil) : self
      @on_message = block
      drain_to_callback!
      self
    end

    # Sends a message to the peer port without blocking the audio render loop.
    def post_message(message : WorkletMessage) : Nil
      if peer = @peer
        peer.deliver(message)
      end
    end

    # Pops the next queued message if one is waiting, or returns `nil`.
    def try_receive? : WorkletMessage?
      @mutex.synchronize do
        @inbox.empty? ? nil : @inbox.shift
      end
    end

    def pending_count : Int32
      @mutex.synchronize { @inbox.size }
    end

    def drain(& : WorkletMessage ->) : Nil
      loop do
        found = false
        msg : WorkletMessage = nil
        @mutex.synchronize do
          unless @inbox.empty?
            msg = @inbox.shift
            found = true
          end
        end
        break unless found

        yield msg
      end
    end

    protected def deliver(message : WorkletMessage) : Nil
      callback = @on_message
      if callback
        callback.call(message)
      else
        @mutex.synchronize { @inbox.push(message) }
      end
    end

    private def drain_to_callback! : Nil
      return unless callback = @on_message

      drain { |msg| callback.call(msg) }
    end
  end

  # Compile-time processor registry replacing browser `AudioWorklet.addModule(url)`.
  # Processors are registered by name with factory blocks on `context.audio_worklet`.
  class AudioWorklet
    alias ProcessorFactory = AudioWorkletNodeOptions -> AudioWorkletProcessor

    @factories : Hash(String, ProcessorFactory)

    def initialize
      @factories = {} of String => ProcessorFactory
    end

    def register_processor(name : String, &factory : AudioWorkletNodeOptions -> AudioWorkletProcessor) : self
      raise GraphError.new(GraphError::Kind::InvalidAudioWorkletOptions, "processor name cannot be empty") if name.empty?

      @factories[name] = factory
      self
    end

    def registered?(name : String) : Bool
      @factories.has_key?(name)
    end

    def registered_names : Array(String)
      @factories.keys
    end

    def instantiate(name : String, options : AudioWorkletNodeOptions) : AudioWorkletProcessor
      factory = @factories[name]? ||
                raise GraphError.new(GraphError::Kind::InvalidAudioWorkletOptions, "unregistered worklet processor: #{name}")
      factory.call(options)
    end
  end

  # Real-time render load and underrun telemetry (W3C WebAudio 1.1 `AudioRenderCapacity`).
  class AudioRenderCapacity
    getter? active : Bool = false
    getter update_interval : Float64 = 1.0
    getter average_load : Float64 = 0.0
    getter peak_load : Float64 = 0.0
    getter underrun_ratio : Float64 = 0.0
    getter quantum_count : Int64 = 0_i64

    @window_load_sum : Float64 = 0.0
    @window_peak_load : Float64 = 0.0
    @window_underruns : Int64 = 0_i64
    @window_quanta : Int64 = 0_i64
    @window_elapsed : Float64 = 0.0
    @on_update : (AudioRenderCapacityEvent -> Nil)? = nil

    def on_update(&block : AudioRenderCapacityEvent -> Nil) : self
      @on_update = block
      self
    end

    def start(update_interval : Float64 = 1.0) : self
      @update_interval = Math.max(update_interval, 0.01)
      @active = true
      reset_window!
      self
    end

    def stop : self
      @active = false
      self
    end

    def record_quantum(render_seconds : Float64, budget_seconds : Float64, timestamp : Float64) : Nil
      return unless @active && budget_seconds > 0.0

      load = render_seconds / budget_seconds
      @quantum_count += 1
      @window_quanta += 1
      @window_load_sum += load
      @window_peak_load = load if load > @window_peak_load
      @window_underruns += 1 if load > 1.0
      @window_elapsed += budget_seconds

      @average_load = @window_load_sum / @window_quanta.to_f64
      @peak_load = @window_peak_load
      @underrun_ratio = @window_underruns.to_f64 / @window_quanta.to_f64

      if @window_elapsed >= @update_interval
        event = AudioRenderCapacityEvent.new(timestamp, @average_load, @peak_load, @underrun_ratio)
        @on_update.try(&.call(event))
        reset_window!
      end
    end

    private def reset_window! : Nil
      @window_load_sum = 0.0
      @window_peak_load = 0.0
      @window_underruns = 0_i64
      @window_quanta = 0_i64
      @window_elapsed = 0.0
    end
  end
end

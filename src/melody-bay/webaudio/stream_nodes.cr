module MelodyBay
  # Streaming decoded audio source backed by `Kino::Audio::Decoder` (Crystal/Kino
  # adaptation of `MediaElementAudioSourceNode`). Decodes chunks on demand from
  # any `IO` (file, memory, pipe, socket) without loading the entire asset into RAM.
  class StreamAudioSourceNode < AudioNode
    getter decoder : Kino::Audio::Decoder
    property? playing : Bool = false
    property? loop : Bool = false
    getter? ended : Bool = false
    @on_ended : (-> Nil)? = nil
    @scratch : Slice(Float32)

    def initialize(node_id : Int32, context : AudioContext, @decoder : Kino::Audio::Decoder)
      super(node_id, context)
      @scratch = Slice(Float32).new(RENDER_QUANTUM_SIZE * @decoder.channels, 0.0_f32)
    end

    def number_of_inputs : Int32
      0
    end

    def number_of_outputs : Int32
      1
    end

    def on_ended(&block : -> Nil) : self
      @on_ended = block
      self
    end

    def play : self
      @playing = true
      @ended = false
      self
    end

    def pause : self
      @playing = false
      self
    end

    def seek(seconds : Float64) : self
      raise GraphError.new(GraphError::Kind::NegativeTime) if seconds < 0.0

      frame = (seconds * @decoder.sample_rate.to_f64).round.to_i64
      @decoder.seek(frame)
      @ended = false
      self
    end

    def current_time : Float64
      @decoder.current_frame.to_f64 / @decoder.sample_rate.to_f64
    end

    def read_quantum(frames : Int32) : Array(AudioBus)
      ch = @decoder.channels
      return Array(AudioBus).new(frames, AudioBus.silent(ch)) if !@playing || @ended

      needed = frames * ch
      @scratch = Slice(Float32).new(needed, 0.0_f32) if @scratch.size < needed
      buf = @scratch[0, needed]
      buf.fill(0.0_f32)

      filled = read_frames_with_loop(buf, frames, ch)
      if filled < frames && !@loop
        @ended = true
        @playing = false
        @on_ended.try(&.call)
      end

      Array(AudioBus).new(frames) do |i|
        if ch == 1
          AudioBus.mono(buf[i])
        else
          AudioBus.stereo(buf[i * 2], buf[i * 2 + 1])
        end
      end
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = StreamAudioSourceNode.new(@node_id, ctx, @decoder)
      copy.label = @label
      copy.channel_config = @channel_config
      copy.playing = @playing
      copy.loop = @loop
      copy
    end

    private def read_frames_with_loop(buf : Slice(Float32), frames : Int32, ch : Int32) : Int32
      total = 0
      while total < frames
        slice = buf[total * ch, (frames - total) * ch]
        got = @decoder.read(slice)
        if got == 0
          break unless @loop

          @decoder.seek(0_i64)
          got = @decoder.read(slice)
          break if got == 0
        end
        total += got
      end
      total
    end
  end

  # Live audio capture source backed by `Garnet::Audio::Capture` (Crystal/Garnet
  # adaptation of `MediaStreamAudioSourceNode` / `MediaStreamTrackAudioSourceNode`).
  class CaptureAudioSourceNode < AudioNode
    getter capture : Garnet::Audio::Capture
    @scratch : Slice(Float32)

    def initialize(node_id : Int32, context : AudioContext, @capture : Garnet::Audio::Capture)
      super(node_id, context)
      @scratch = Slice(Float32).new(RENDER_QUANTUM_SIZE * @capture.channels, 0.0_f32)
    end

    def number_of_inputs : Int32
      0
    end

    def number_of_outputs : Int32
      1
    end

    def read_quantum(frames : Int32) : Array(AudioBus)
      ch = @capture.channels
      needed = frames * ch
      @scratch = Slice(Float32).new(needed, 0.0_f32) if @scratch.size < needed
      buf = @scratch[0, needed]
      buf.fill(0.0_f32)

      read_count = @capture.read(buf)
      Array(AudioBus).new(frames) do |i|
        if i >= read_count
          AudioBus.silent(ch)
        elsif ch == 1
          AudioBus.mono(buf[i])
        elsif ch == 2
          AudioBus.stereo(buf[i * 2], buf[i * 2 + 1])
        else
          AudioBus.from_channels(Array(Float32).new(ch) { |channel_idx| buf[i * ch + channel_idx] })
        end
      end
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = CaptureAudioSourceNode.new(@node_id, ctx, @capture)
      copy.label = @label
      copy.channel_config = @channel_config
      copy
    end
  end

  # Audio stream sink node (Crystal/Garnet/Kino adaptation of
  # `MediaStreamAudioDestinationNode`). Captures rendered quanta into a ring of
  # `AudioBuffer`s, a `Garnet::Audio::Recording`, a `Kino::Audio` encoded stream,
  # or an `on_quantum` callback.
  class StreamAudioDestinationNode < AudioNode
    getter captured_frames : Int64 = 0_i64
    getter max_queued_quanta : Int32
    @queue : Deque(AudioBuffer)
    @recording : Garnet::Audio::Recording?
    @on_quantum : (AudioBuffer -> Nil)? = nil
    @mutex : Mutex

    def initialize(
      node_id : Int32,
      context : AudioContext,
      channels : Int32 = 2,
      @max_queued_quanta : Int32 = 256,
      record_to_memory : Bool = true,
    )
      ch = channels.clamp(1, 32)
      super(
        node_id,
        context,
        ChannelConfig.new(ch, ChannelCountMode::Explicit, ChannelInterpretation::Speakers)
      )
      @queue = Deque(AudioBuffer).new
      @mutex = Mutex.new(:reentrant)
      @recording = record_to_memory ? Garnet::Audio::Recording.new(context.sample_rate, ch) : nil
    end

    def number_of_inputs : Int32
      1
    end

    def number_of_outputs : Int32
      0
    end

    def on_quantum(&block : AudioBuffer -> Nil) : self
      @on_quantum = block
      self
    end

    # Pops the oldest captured quantum `AudioBuffer`, or `nil` if none are queued.
    def read_buffer? : AudioBuffer?
      @mutex.synchronize { @queue.empty? ? nil : @queue.shift }
    end

    def queued_quanta : Int32
      @mutex.synchronize { @queue.size }
    end

    def recording : Garnet::Audio::Recording?
      @recording
    end

    # Encodes accumulated captured PCM via `Kino::Audio.encode` (WAV, FLAC, MP3,
    # Ogg Vorbis, Ogg Opus, AAC, MP4, AIFF, CAF).
    def encode(
      format : Kino::Audio::Format,
      io : IO,
      *,
      bitrate : Int32 = 192_000,
      bits_per_sample : Int32 = 16,
    ) : Nil
      rec = @recording || raise GraphError.new(GraphError::Kind::InvalidState, "in-memory recording disabled")
      raise GraphError.new(GraphError::Kind::InvalidState, "no audio captured") if rec.empty?

      Kino::Audio.encode(
        format,
        io,
        rec.samples,
        sample_rate: rec.sample_rate,
        channels: rec.channels,
        bitrate: bitrate,
        bits_per_sample: bits_per_sample
      )
    end

    def clear : Nil
      @mutex.synchronize { @queue.clear }
      @recording.try(&.clear)
      @captured_frames = 0_i64
    end

    protected def push_quantum(buses : Array(AudioBus)) : Nil
      return if buses.empty?

      ch = channel_count
      frames = buses.size
      planar = Array(Slice(Float32)).new(ch) { Slice(Float32).new(frames, 0.0_f32) }
      interleaved = Slice(Float32).new(frames * ch, 0.0_f32)

      frames.times do |frame_idx|
        bus = buses[frame_idx].mix_to_channels(ch, channel_interpretation)
        ch.times do |channel_idx|
          sample = bus.channel_or_zero(channel_idx)
          planar[channel_idx][frame_idx] = sample
          interleaved[frame_idx * ch + channel_idx] = sample
        end
      end

      buf = AudioBuffer.build_unchecked(@context.sample_rate, frames, planar)
      @captured_frames += frames

      @recording.try(&.append(interleaved))
      @mutex.synchronize do
        @queue.shift if @queue.size >= @max_queued_quanta
        @queue.push(buf)
      end
      @on_quantum.try(&.call(buf))
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = StreamAudioDestinationNode.new(@node_id, ctx, channel_count, @max_queued_quanta)
      copy.label = @label
      copy
    end
  end
end

module MelodyBay
  # Multi-channel non-interleaved Float32 PCM audio buffer.
  class AudioBuffer
    getter sample_rate : Int32
    getter length : Int32
    @channel_buffers : Array(Slice(Float32))

    def initialize(number_of_channels : Int32, @length : Int32, @sample_rate : Int32)
      validate_dimensions!(number_of_channels, @length, @sample_rate)
      @channel_buffers = Array(Slice(Float32)).new(number_of_channels) do
        Slice(Float32).new(@length, 0.0_f32)
      end
    end

    protected def initialize(
      @sample_rate : Int32,
      @length : Int32,
      @channel_buffers : Array(Slice(Float32)),
      unchecked : Bool,
    )
      _ = unchecked
    end

    def self.from_mono(sample_rate : Int32, samples : Indexable(Float32), length : Int32 = samples.size) : self
      from_channels(sample_rate, length, [samples])
    end

    def self.from_interleaved_pcm(samples : Slice(Float32), sample_rate : Int32, channels : Int32) : self
      ch = Math.max(channels, 1)
      frames = samples.size // ch
      raise GraphError.new(GraphError::Kind::InvalidAudioBuffer) if frames <= 0

      planar = Array(Slice(Float32)).new(ch) do |channel_idx|
        Slice(Float32).new(frames) { |frame_idx| samples[frame_idx * ch + channel_idx] }
      end
      build_unchecked(sample_rate, frames, planar)
    end

    def self.from_stereo(
      sample_rate : Int32,
      left : Indexable(Float32),
      right : Indexable(Float32),
      length : Int32 = Math.max(left.size, right.size),
    ) : self
      from_channels(sample_rate, length, [left, right])
    end

    def self.from_channels(
      sample_rate : Int32,
      length : Int32,
      channels : Indexable(Indexable(Float32)),
    ) : self
      if channels.empty? || channels.size > 32 || length <= 0 || !(3_000..384_000).includes?(sample_rate)
        raise GraphError.new(GraphError::Kind::InvalidAudioBuffer)
      end
      buffers = Array(Slice(Float32)).new(channels.size) do |channel_idx|
        src = channels[channel_idx]
        buf = Slice(Float32).new(length, 0.0_f32)
        copy_len = Math.min(length, src.size)
        copy_len.times { |i| buf[i] = src[i] }
        buf
      end
      new(sample_rate, length, buffers, unchecked: true)
    end

    # Internal unchecked builder allowing arbitrary sample rates or lengths
    # (e.g., offline sequencer renders at test rates).
    def self.build_unchecked(sample_rate : Int32, length : Int32, buffers : Array(Slice(Float32))) : self
      new(Math.max(sample_rate, 1), length, buffers, unchecked: true)
    end

    def self.from_frames(sample_rate : Int32, frames : Indexable(StereoFrame)) : self
      len = frames.size
      left = Slice(Float32).new(len, 0.0_f32)
      right = Slice(Float32).new(len, 0.0_f32)
      len.times do |i|
        left[i] = frames[i].left
        right[i] = frames[i].right
      end
      build_unchecked(sample_rate, len, [left, right])
    end

    def channels : Int32
      @channel_buffers.size
    end

    def number_of_channels : Int32
      @channel_buffers.size
    end

    def duration : Float64
      @length.to_f64 / @sample_rate.to_f64
    end

    def channel_data(channel : Int32) : Slice(Float32)
      if channel < 0 || channel >= @channel_buffers.size
        raise GraphError.new(GraphError::Kind::InvalidChannel)
      end
      @channel_buffers[channel]
    end

    def channel_data?(channel : Int32) : Slice(Float32)?
      @channel_buffers[channel]?
    end

    def copy_from_channel(
      destination : Slice(Float32),
      channel : Int32,
      start_in_channel : Int32 = 0,
    ) : Nil
      raise GraphError.new(GraphError::Kind::InvalidAudioBuffer) if start_in_channel < 0

      source = channel_data(channel)
      return if start_in_channel >= source.size

      available = source.size - start_in_channel
      count = Math.min(destination.size, available)
      count.times { |i| destination[i] = source[start_in_channel + i] }
    end

    def copy_to_channel(
      source : Indexable(Float32),
      channel : Int32,
      start_in_channel : Int32 = 0,
    ) : Nil
      raise GraphError.new(GraphError::Kind::InvalidAudioBuffer) if start_in_channel < 0

      destination = channel_data(channel)
      return if start_in_channel >= destination.size

      available = destination.size - start_in_channel
      count = Math.min(source.size, available)
      count.times { |i| destination[start_in_channel + i] = source[i] }
    end

    def dup : AudioBuffer
      copied = @channel_buffers.map(&.dup)
      AudioBuffer.build_unchecked(@sample_rate, @length, copied)
    end

    def ==(other : self) : Bool
      @sample_rate == other.sample_rate &&
        @length == other.length &&
        @channel_buffers == other.channel_buffers_raw
    end

    protected def channel_buffers_raw : Array(Slice(Float32))
      @channel_buffers
    end

    # Internal fractional-time lookup helpers used during rendering.
    def bus_at_index(index : Int32) : AudioBus
      return AudioBus.silent(1) if @channel_buffers.empty?

      case @channel_buffers.size
      when 1
        AudioBus.mono(sample_at(0, index))
      when 2
        AudioBus.stereo(sample_at(0, index), sample_at(1, index))
      else
        arr = Array(Float32).new(@channel_buffers.size) { |channel_idx| sample_at(channel_idx, index) }
        AudioBus.from_channels(arr)
      end
    end

    def bus_at(time : Float64) : AudioBus
      return bus_at_index(0) if !time.finite? || time <= 0.0

      pos = time * @sample_rate.to_f64
      idx = pos.floor.to_i
      frac = (pos - idx.to_f64).to_f32
      first = bus_at_index(idx)
      return first if frac <= Float32::EPSILON

      second = bus_at_index(idx + 1)
      first.interpolate(second, frac)
    end

    def bus_at_looping(time : Float64, loop_start : Float64, loop_end : Float64) : AudioBus
      return bus_at_index(0) if !time.finite? || time <= 0.0

      pos = time * @sample_rate.to_f64
      idx = Math.max(pos.floor.to_i, 0)
      frac = (pos - idx.to_f64).to_f32
      first = bus_at_index(idx)
      return first if frac <= Float32::EPSILON

      loop_start_frame = Math.max((loop_start * @sample_rate.to_f64).round.to_i, 0)
      loop_end_frame = Math.max((loop_end * @sample_rate.to_f64).round.to_i, loop_start_frame + 1)
      next_idx = idx + 1
      next_idx = loop_start_frame if next_idx >= loop_end_frame
      second = bus_at_index(next_idx)
      first.interpolate(second, frac)
    end

    def bus_between(
      start_time : Float64,
      end_time : Float64,
      loop_range : Tuple(Float64, Float64)?,
    ) : AudioBus
      if !start_time.finite? || !end_time.finite? || end_time <= start_time
        return sample_loop_or_plain(start_time, loop_range)
      end

      source_frames = (end_time - start_time).abs * @sample_rate.to_f64
      return sample_loop_or_plain(start_time, loop_range) if source_frames <= 1.0

      samples = source_frames.ceil.to_i.clamp(2, 32)
      sum = AudioBus.silent(number_of_channels)
      samples.times do |i|
        amount = (i.to_f64 + 0.5) / samples.to_f64
        time = start_time + (end_time - start_time) * amount
        bus = if range = loop_range
                wrapped = DSP.wrap_loop_source_time(time, range[0], range[1], 1.0_f32)
                bus_at_looping(wrapped, range[0], range[1])
              else
                bus_at(time)
              end
        sum = sum + bus
      end
      sum.scaled(1.0_f32 / samples.to_f32)
    end

    def convolver_normalization_scale : Float32
      gain_calibration = 0.00125_f32
      gain_calibration_rate = 44_100.0_f32
      min_power = 0.000_125_f32

      sample_count = number_of_channels * @length
      return 1.0_f32 if sample_count == 0

      sum_sq = 0.0_f64
      @channel_buffers.each do |buf|
        buf.each { |sample| sum_sq += sample.to_f64 * sample.to_f64 }
      end
      power = (sum_sq / sample_count.to_f64).to_f32
      return 1.0_f32 unless power.finite?

      scale = (1.0_f32 / Math.sqrt(Math.max(power, min_power))) * gain_calibration
      scale *= gain_calibration_rate / @sample_rate.to_f32
      scale *= 0.5_f32 if number_of_channels == 4
      scale
    end

    def sample_at(channel : Int32, index : Int32) : Float32
      return 0.0_f32 if index < 0 || channel < 0 || channel >= @channel_buffers.size

      buf = @channel_buffers[channel]
      index < buf.size ? buf[index] : 0.0_f32
    end

    private def sample_loop_or_plain(time : Float64, loop_range : Tuple(Float64, Float64)?) : AudioBus
      if range = loop_range
        bus_at_looping(time, range[0], range[1])
      else
        bus_at(time)
      end
    end

    private def validate_dimensions!(channels : Int32, length : Int32, sample_rate : Int32) : Nil
      if channels <= 0 || channels > 32 || length <= 0 || !(3_000..384_000).includes?(sample_rate)
        raise GraphError.new(GraphError::Kind::InvalidAudioBuffer)
      end
    end
  end
end

module MelodyBay
  # Interleaved stereo sample pair.
  struct StereoFrame
    ZERO = new(0.0_f32, 0.0_f32)

    property left : Float32
    property right : Float32

    def initialize(@left : Float32 = 0.0_f32, @right : Float32 = 0.0_f32)
    end

    def +(other : self) : self
      StereoFrame.new(@left + other.left, @right + other.right)
    end

    def -(other : self) : self
      StereoFrame.new(@left - other.left, @right - other.right)
    end

    def *(other : Float32) : self
      StereoFrame.new(@left * other, @right * other)
    end
  end

  # Single-frame multi-channel audio bus used internally by graph nodes.
  struct AudioBus
    getter channel_count : Int32
    @left : Float32
    @right : Float32
    @multi : Array(Float32)?

    def initialize(@channel_count : Int32, @left : Float32, @right : Float32, @multi : Array(Float32)? = nil)
    end

    def self.silent(channels : Int32) : self
      count = Math.max(channels, 1)
      if count <= 2
        new(count, 0.0_f32, 0.0_f32)
      else
        new(count, 0.0_f32, 0.0_f32, Array(Float32).new(count, 0.0_f32))
      end
    end

    def self.mono(sample : Float32) : self
      new(1, sample, sample)
    end

    def self.stereo(left : Float32, right : Float32) : self
      new(2, left, right)
    end

    def self.from_frame(frame : StereoFrame) : self
      new(2, frame.left, frame.right)
    end

    def self.from_channels(channels : Array(Float32)) : self
      case channels.size
      when 0 then mono(0.0_f32)
      when 1 then mono(channels[0])
      when 2 then stereo(channels[0], channels[1])
      else        new(channels.size, channels[0], channels[1], channels)
      end
    end

    def [](index : Int32) : Float32
      channel(index)
    end

    def channel(index : Int32) : Float32
      if multi = @multi
        if index >= 0 && index < multi.size
          multi[index]
        else
          multi.first? || 0.0_f32
        end
      elsif @channel_count == 1
        @left
      elsif index == 0
        @left
      elsif index == 1
        @right
      else
        @left
      end
    end

    def channel_or_zero(index : Int32) : Float32
      if multi = @multi
        index >= 0 && index < multi.size ? multi[index] : 0.0_f32
      elsif @channel_count == 1
        index == 0 ? @left : 0.0_f32
      else
        case index
        when 0 then @left
        when 1 then @right
        else        0.0_f32
        end
      end
    end

    def to_frame : StereoFrame
      StereoFrame.new(channel(0), channel(1))
    end

    def to_array : Array(Float32)
      if multi = @multi
        multi.dup
      elsif @channel_count == 1
        [@left]
      else
        [@left, @right]
      end
    end

    def scaled(gain : Float32) : self
      if multi = @multi
        AudioBus.from_channels(multi.map { |sample| sample * gain })
      elsif @channel_count == 1
        AudioBus.mono(@left * gain)
      else
        AudioBus.stereo(@left * gain, @right * gain)
      end
    end

    def +(other : self) : self
      max_ch = Math.max(@channel_count, other.channel_count)
      if max_ch == 1
        AudioBus.mono(@left + other.channel_or_zero(0))
      elsif max_ch == 2
        AudioBus.stereo(
          channel_or_zero(0) + other.channel_or_zero(0),
          channel_or_zero(1) + other.channel_or_zero(1)
        )
      else
        arr = Array(Float32).new(max_ch) do |i|
          channel_or_zero(i) + other.channel_or_zero(i)
        end
        AudioBus.from_channels(arr)
      end
    end

    def interpolate(other : self, amount : Float32) : self
      max_ch = Math.max(@channel_count, other.channel_count)
      inv = 1.0_f32 - amount
      if max_ch == 1
        AudioBus.mono(channel(0) * inv + other.channel(0) * amount)
      elsif max_ch == 2
        AudioBus.stereo(
          channel(0) * inv + other.channel(0) * amount,
          channel(1) * inv + other.channel(1) * amount
        )
      else
        arr = Array(Float32).new(max_ch) do |i|
          channel(i) * inv + other.channel(i) * amount
        end
        AudioBus.from_channels(arr)
      end
    end

    def has_signal? : Bool
      if multi = @multi
        multi.any? { |sample| sample.abs > Float32::EPSILON }
      elsif @channel_count == 1
        @left.abs > Float32::EPSILON
      else
        @left.abs > Float32::EPSILON || @right.abs > Float32::EPSILON
      end
    end

    # WebAudio channel upmix/downmix rules.
    def apply_channel_config(config : ChannelConfig) : AudioBus
      case config.channel_count_mode
      when .max?
        self
      when .explicit?
        target = Math.max(config.channel_count, 1)
        mix_to_channels(target, config.channel_interpretation)
      when .clamped_max?
        target = Math.max(Math.min(@channel_count, Math.max(config.channel_count, 1)), 1)
        mix_to_channels(target, config.channel_interpretation)
      else
        self
      end
    end

    def mix_to_channels(target : Int32, interpretation : ChannelInterpretation) : AudioBus
      if interpretation.speakers?
        mix_speaker_layout(target)
      else
        mix_discrete_layout(target)
      end
    end

    def downmix_mono : Float32
      mix_speaker_layout(1).channel(0)
    end

    def mix_speaker_layout(output_channels : Int32) : AudioBus
      out_ch = Math.max(output_channels, 1)
      return self if @channel_count == out_ch

      case @channel_count
      when 1 then upmix_mono(out_ch)
      when 2 then mix_stereo(out_ch)
      when 4 then mix_quad(out_ch)
      when 6 then mix_51(out_ch)
      else        mix_discrete_layout(out_ch)
      end
    end

    private def upmix_mono(out_ch : Int32) : AudioBus
      case out_ch
      when 2 then AudioBus.stereo(channel(0), channel(0))
      when 4 then AudioBus.from_channels([channel(0), channel(0), 0.0_f32, 0.0_f32])
      when 6 then AudioBus.from_channels([0.0_f32, 0.0_f32, channel(0), 0.0_f32, 0.0_f32, 0.0_f32])
      else        mix_discrete_layout(out_ch)
      end
    end

    private def mix_stereo(out_ch : Int32) : AudioBus
      case out_ch
      when 1 then AudioBus.mono(0.5_f32 * (channel(0) + channel(1)))
      when 4 then AudioBus.from_channels([channel(0), channel(1), 0.0_f32, 0.0_f32])
      when 6 then AudioBus.from_channels([channel(0), channel(1), 0.0_f32, 0.0_f32, 0.0_f32, 0.0_f32])
      else        mix_discrete_layout(out_ch)
      end
    end

    private def mix_quad(out_ch : Int32) : AudioBus
      case out_ch
      when 1
        AudioBus.mono(0.25_f32 * (channel(0) + channel(1) + channel(2) + channel(3)))
      when 2
        AudioBus.stereo(0.5_f32 * (channel(0) + channel(2)), 0.5_f32 * (channel(1) + channel(3)))
      when 6
        AudioBus.from_channels([channel(0), channel(1), 0.0_f32, 0.0_f32, channel(2), channel(3)])
      else
        mix_discrete_layout(out_ch)
      end
    end

    private def mix_51(out_ch : Int32) : AudioBus
      case out_ch
      when 1 then downmix_51_to_mono
      when 2 then downmix_51_to_stereo
      when 4 then downmix_51_to_quad
      else        mix_discrete_layout(out_ch)
      end
    end

    def mix_discrete_layout(output_channels : Int32) : AudioBus
      out_ch = Math.max(output_channels, 1)
      if out_ch == 1
        AudioBus.mono(channel_or_zero(0))
      elsif out_ch == 2
        AudioBus.stereo(channel_or_zero(0), channel_or_zero(1))
      else
        arr = Array(Float32).new(out_ch) { |i| channel_or_zero(i) }
        AudioBus.from_channels(arr)
      end
    end

    private def downmix_51_to_mono : AudioBus
      front_gain = Math.sqrt(0.5_f32)
      sample = front_gain * (channel(0) + channel(1)) +
               channel(2) +
               0.5_f32 * (channel(4) + channel(5))
      AudioBus.mono(sample)
    end

    private def downmix_51_to_stereo : AudioBus
      center_gain = Math.sqrt(0.5_f32)
      left = channel(0) + center_gain * channel(2) + 0.5_f32 * channel(4)
      right = channel(1) + center_gain * channel(2) + 0.5_f32 * channel(5)
      AudioBus.stereo(left, right)
    end

    private def downmix_51_to_quad : AudioBus
      gain = Math.sqrt(0.5_f32)
      AudioBus.from_channels([
        channel(0) + gain * channel(2),
        channel(1) + gain * channel(2),
        channel(4),
        channel(5),
      ])
    end
  end
end

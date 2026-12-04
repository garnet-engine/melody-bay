module MelodyBay
  class AudioBuffer
    # Converts a `Garnet::Audio::Sound` (interleaved stereo PCM) into a
    # 2-channel `MelodyBay::AudioBuffer`.
    def self.from_sound(sound : Garnet::Audio::Sound) : AudioBuffer
      frames = sound.frames
      interleaved = sound.samples
      left = Slice(Float32).new(frames) { |i| interleaved[i * 2] }
      right = Slice(Float32).new(frames) { |i| interleaved[i * 2 + 1] }
      AudioBuffer.build_unchecked(sound.sample_rate, frames, [left, right])
    end

    # Converts this `AudioBuffer` into an owned `Garnet::Audio::Sound`
    # (interleaved stereo Float32 clamped to `[-1, 1]`).
    def to_sound : Garnet::Audio::Sound
      Garnet::Audio.check_rate(@sample_rate)
      frame_count = Math.max(@length, 1)
      interleaved = Slice(Float32).new(frame_count * 2, 0.0_f32)

      @length.times do |i|
        bus = bus_at_index(i)
        stereo = bus.mix_speaker_layout(2)
        interleaved[i * 2] = sanitize_sound_sample(stereo.channel(0))
        interleaved[i * 2 + 1] = sanitize_sound_sample(stereo.channel(1))
      end

      Garnet::Audio::Sound.new(interleaved, @sample_rate)
    end

    private def sanitize_sound_sample(value : Float32) : Float32
      value.finite? ? value.clamp(-1.0_f32, 1.0_f32) : 0.0_f32
    end
  end

  class TimedSequence
    # Renders the full sequence offline into a `Garnet::Audio::Sound`.
    def to_sound(sample_rate : Int32 = Garnet::Audio::SAMPLE_RATE) : Garnet::Audio::Sound
      render_offline(sample_rate).to_sound
    end
  end

  # Live streaming bridge between a `MelodyBay::AudioRenderer` and `Garnet::Audio`.
  # Automatically subclasses `Garnet::Audio::SoundSource` when available in `garnet-audio`.
  {% if Garnet::Audio.has_constant?("SoundSource") %}
    class GarnetSoundSource < Garnet::Audio::SoundSource
      getter renderer : AudioRenderer

      def initialize(@renderer : AudioRenderer)
      end

      def render(output : Slice(Float32), sample_rate : Int32) : Int32
        @renderer.render(output, sample_rate)
      end

      def finished? : Bool
        @renderer.finished?
      end
    end
  {% else %}
    class GarnetSoundSource
      getter renderer : AudioRenderer

      def initialize(@renderer : AudioRenderer)
      end

      def render(output : Slice(Float32), sample_rate : Int32) : Int32
        @renderer.render(output, sample_rate)
      end

      def finished? : Bool
        @renderer.finished?
      end
    end
  {% end %}
end

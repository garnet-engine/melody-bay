module MelodyBay
  # Abstract streaming stereo PCM renderer producing interleaved Float32 samples.
  abstract class AudioRenderer
    property gain : Float32 = 1.0_f32
    @stopped : Bool = false

    # Renders up to `output.size // 2` interleaved stereo frames into `output`.
    # Returns the number of stereo frames written.
    abstract def render(output : Slice(Float32), sample_rate : Int32) : Int32

    def finished? : Bool
      @stopped
    end

    def stop : Nil
      @stopped = true
    end
  end

  # Streaming 128-sample render-quantum renderer for a live `AudioContext` graph.
  class GraphAudioRenderer < AudioRenderer
    getter sample_rate : Int32
    getter elapsed_seconds : Float64 = 0.0
    @compiled : CompiledGraph
    @runtime : GraphRuntime

    def initialize(@compiled : CompiledGraph, sample_rate : Int32 = 48_000)
      @sample_rate = Math.max(sample_rate, 1)
      @runtime = @compiled.create_runtime
    end

    def render(output : Slice(Float32), sample_rate : Int32 = @sample_rate) : Int32
      total_frames = output.size // 2
      return 0 if total_frames <= 0 || finished?

      rate = sample_rate > 0 ? sample_rate : @sample_rate
      sample_dt = 1.0 / rate.to_f64
      g = Math.max(@gain, 0.0_f32)
      offset = 0

      while offset < total_frames
        q_frames = Math.min(total_frames - offset, RENDER_QUANTUM_SIZE)
        frames = @compiled.render_frame_quantum(
          @elapsed_seconds,
          @elapsed_seconds,
          sample_dt,
          q_frames,
          commit_source_state: true,
          note: nil,
          runtime: @runtime
        )
        q_frames.times do |i|
          idx = (offset + i) * 2
          output[idx] = frames[i].left * g
          output[idx + 1] = frames[i].right * g
        end
        @elapsed_seconds += sample_dt * q_frames.to_f64
        offset += q_frames
      end

      total_frames
    end
  end
end

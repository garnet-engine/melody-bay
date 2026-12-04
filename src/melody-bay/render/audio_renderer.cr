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
  # Synchronizes `current_time`, `state` (`Running`/`Suspended`/`Interrupted`/`Closed`),
  # `sink_id` (`AudioSinkType::None`), `render_capacity`, and live graph mutations
  # automatically when constructed from an `AudioContext`.
  class GraphAudioRenderer < AudioRenderer
    getter sample_rate : Int32
    getter elapsed_seconds : Float64 = 0.0
    @context : AudioContext?
    @graph_version : UInt64 = 0_u64
    @compiled : CompiledGraph
    @runtime : GraphRuntime

    def initialize(context : AudioContext, sample_rate : Int32 = context.sample_rate)
      @context = context
      @sample_rate = Math.max(sample_rate, 1)
      @graph_version = context.graph_version
      @compiled = context.compile
      @runtime = @compiled.create_runtime
    end

    def initialize(@compiled : CompiledGraph, sample_rate : Int32 = 48_000)
      @context = nil
      @sample_rate = Math.max(sample_rate, 1)
      @runtime = @compiled.create_runtime
    end

    def finished? : Bool
      @stopped || (@context.try(&.state.closed?) || false)
    end

    def render(output : Slice(Float32), sample_rate : Int32 = @sample_rate) : Int32
      total_frames = output.size // 2
      return 0 if total_frames <= 0 || finished?

      if ctx = @context
        unless ctx.state.running?
          output[0, total_frames * 2].fill(0.0_f32)
          return total_frames
        end
        sync_live_graph!(ctx)
      end

      rate = sample_rate > 0 ? sample_rate : @sample_rate
      sample_dt = 1.0 / rate.to_f64
      g = Math.max(@gain, 0.0_f32)
      silent_sink = @context.try(&.silent_sink?) || false
      offset = 0

      while offset < total_frames
        q_frames = Math.min(total_frames - offset, RENDER_QUANTUM_SIZE)
        t0 = Time.instant
        frames = @compiled.render_frame_quantum(
          @elapsed_seconds,
          @elapsed_seconds,
          sample_dt,
          q_frames,
          commit_source_state: true,
          note: nil,
          runtime: @runtime
        )
        render_elapsed = (Time.instant - t0).total_seconds

        write_quantum_output(output, offset, frames, q_frames, silent_sink ? 0.0_f32 : g)

        quantum_seconds = sample_dt * q_frames.to_f64
        @elapsed_seconds += quantum_seconds
        if ctx = @context
          ctx.advance_time(quantum_seconds)
          ctx.render_capacity.record_quantum(render_elapsed, quantum_seconds, @elapsed_seconds)
        end
        offset += q_frames
      end

      total_frames
    end

    private def sync_live_graph!(ctx : AudioContext) : Nil
      return if ctx.graph_version == @graph_version

      @compiled = ctx.compile
      @runtime.resize_for(ctx.nodes.size)
      @graph_version = ctx.graph_version
    end

    private def write_quantum_output(
      output : Slice(Float32),
      offset : Int32,
      frames : Array(StereoFrame),
      q_frames : Int32,
      gain : Float32,
    ) : Nil
      q_frames.times do |i|
        idx = (offset + i) * 2
        output[idx] = frames[i].left * gain
        output[idx + 1] = frames[i].right * gain
      end
    end
  end
end

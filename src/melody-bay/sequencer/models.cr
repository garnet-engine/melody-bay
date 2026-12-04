module MelodyBay
  # Musical pitch represented by MIDI note number (0..127).
  struct Note
    NAMES = {"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"}

    getter midi : UInt8

    def initialize(midi : Int)
      @midi = midi.clamp(0, 127).to_u8
    end

    def self.from_midi(number : Int) : self
      new(number)
    end

    def self.default : self
      new(69)
    end

    def midi_number : UInt8
      @midi
    end

    def frequency : Float32
      440.0_f32 * (2.0_f32 ** ((@midi.to_f32 - 69.0_f32) / 12.0_f32))
    end

    def name : String
      pitch = @midi.to_i % 12
      octave = (@midi.to_i // 12) - 1
      "#{NAMES[pitch]}#{octave}"
    end
  end

  # Normalized note velocity in `[0.0, 1.0]`.
  struct Velocity
    MIN = new(0.0_f32)
    MAX = new(1.0_f32)

    getter value : Float32

    def initialize(value : Float32)
      @value = value.finite? ? value.clamp(0.0_f32, 1.0_f32) : 0.0_f32
    end
  end

  # Track identifier within a sequence.
  struct TrackId
    getter name : String

    def initialize(@name : String)
    end

    def self.named(name : String) : self
      new(name)
    end

    def self.default : self
      new("main")
    end

    def as_str : String
      @name
    end

    def to_s(io : IO) : Nil
      io << @name
    end
  end

  # Instrument identifier.
  struct InstrumentId
    getter name : String

    def initialize(@name : String)
    end

    def self.named(name : String) : self
      new(name)
    end
  end

  # Song-level metadata.
  struct SequenceMetadata
    property title : String?
    property composer : String?

    def initialize(@title : String? = nil, @composer : String? = nil)
    end
  end

  struct SampleLoop
    getter start_seconds : Float64
    getter end_seconds : Float64

    def initialize(@start_seconds : Float64, @end_seconds : Float64)
    end
  end

  struct SampleEnvelope
    getter points : Array(Tuple(Float64, Float32))

    def initialize(@points : Array(Tuple(Float64, Float32)))
    end
  end

  class SampleInstrument
    property buffer : AudioBuffer
    property root_note : Note
    property finetune_cents : Float32
    property loop_range : SampleLoop?
    property volume : Float32
    property pan : Float32
    property envelope : SampleEnvelope?

    def initialize(
      @buffer : AudioBuffer,
      @root_note : Note,
      @finetune_cents : Float32 = 0.0_f32,
      @loop_range : SampleLoop? = nil,
      @volume : Float32 = 1.0_f32,
      @pan : Float32 = 0.0_f32,
      @envelope : SampleEnvelope? = nil,
    )
    end

    def base_frequency : Float32
      @root_note.frequency * (2.0_f32 ** (@finetune_cents / 1200.0_f32))
    end

    def to_audio_context : AudioContext
      graph = AudioContext.new
      source = graph.create_buffer_source
      graph.label_node(source, "source")
      source.buffer = @buffer
      if lr = @loop_range
        source.loop = true
        source.set_loop_range(lr.start_seconds, lr.end_seconds)
      end

      env_gain = graph.create_gain
      ch_gain = graph.create_gain
      graph.label_node(ch_gain, "channel")
      panner = graph.create_stereo_panner

      apply_envelope(env_gain)
      ch_gain.gain.set_value(Math.max(@volume, 0.0_f32))
      panner.pan.set_value(@pan.clamp(-1.0_f32, 1.0_f32))

      graph.connect(source, env_gain)
      graph.connect(env_gain, ch_gain)
      graph.connect(ch_gain, panner)
      graph.connect(panner, graph.destination)
      graph
    end

    private def apply_envelope(env_gain : GainNode) : Nil
      if env = @envelope
        sorted = env.points.sort_by { |point| point[0] }
        if first = sorted.first?
          env_gain.gain.set_value_at_time(first[1], Math.max(first[0], 0.0))
          sorted.skip(1).each do |point|
            env_gain.gain.linear_ramp_to_value_at_time(point[1], Math.max(point[0], 0.0))
          end
        end
      else
        env_gain.gain.set_value(1.0_f32)
      end
    end
  end

  # Simple built-in synth voice specification.
  struct SynthSpec
    getter waveform : Waveform
    getter attack : Float64
    getter decay : Float64
    getter sustain : Float32
    getter gain : Float32
    getter filter_frequency : Float32?

    def initialize(
      @waveform : Waveform = Waveform::Sine,
      @attack : Float64 = 0.01,
      @decay : Float64 = 0.2,
      @sustain : Float32 = 0.6_f32,
      @gain : Float32 = 0.25_f32,
      @filter_frequency : Float32? = nil,
    )
    end

    def to_audio_context : AudioContext
      graph = AudioContext.new
      osc = graph.create_oscillator(@waveform)
      osc.frequency.set_value(440.0_f32)

      env = graph.create_gain
      graph.label_node(env, "output")
      env.gain.set_value_at_time(0.0_f32, 0.0)
      env.gain.linear_ramp_to_value_at_time(@gain, Math.max(@attack, 0.001))
      env.gain.linear_ramp_to_value_at_time(@gain * @sustain, Math.max(@attack + @decay, 0.002))

      if cutoff = @filter_frequency
        filter = graph.create_biquad_filter(BiquadFilterType::Lowpass)
        filter.frequency.set_value(cutoff)
        graph.connect(osc, filter)
        graph.connect(filter, env)
      else
        graph.connect(osc, env)
      end

      panner = graph.create_stereo_panner
      graph.connect(env, panner)
      graph.connect(panner, graph.destination)
      graph
    end
  end

  # Sequencer instrument backed by a WebAudio `AudioContext` graph, a `SampleInstrument`,
  # or a built-in `SynthSpec`.
  class Instrument
    enum Kind
      Graph
      Sample
      Synth
    end

    getter kind : Kind
    getter graph : AudioContext?
    getter base_note : Note
    getter sample : SampleInstrument?
    getter synth : SynthSpec?

    def initialize(
      @kind : Kind,
      @graph : AudioContext? = nil,
      @base_note : Note = Note.default,
      @sample : SampleInstrument? = nil,
      @synth : SynthSpec? = nil,
    )
    end

    def self.graph(context : AudioContext, base_note : Note = Note.default) : self
      new(Kind::Graph, graph: context, base_note: base_note)
    end

    def self.sample(
      buffer : AudioBuffer,
      root_note : Note,
      finetune_cents : Float32 = 0.0_f32,
      loop_range : SampleLoop? = nil,
      volume : Float32 = 1.0_f32,
      pan : Float32 = 0.0_f32,
      envelope : SampleEnvelope? = nil,
    ) : self
      inst = SampleInstrument.new(
        buffer,
        root_note,
        finetune_cents: finetune_cents.finite? ? finetune_cents : 0.0_f32,
        loop_range: loop_range,
        volume: Math.max(volume, 0.0_f32),
        pan: pan.clamp(-1.0_f32, 1.0_f32),
        envelope: envelope
      )
      new(Kind::Sample, sample: inst)
    end

    def self.synth(
      waveform : Waveform = Waveform::Sine,
      attack : Float64 = 0.01,
      decay : Float64 = 0.2,
      sustain : Float32 = 0.6_f32,
      gain : Float32 = 0.25_f32,
      filter_frequency : Float32? = nil,
    ) : self
      spec = SynthSpec.new(waveform, attack, decay, sustain, gain, filter_frequency)
      new(Kind::Synth, base_note: Note.default, synth: spec)
    end

    def with_base_note(note : Note) : self
      @base_note = note
      self
    end

    def with_finetune_cents(cents : Float32) : self
      if s = @sample
        s.finetune_cents = cents.finite? ? cents : 0.0_f32
      end
      self
    end

    def with_loop_range(start_seconds : Float64, end_seconds : Float64) : self
      if (s = @sample) && start_seconds.finite? && end_seconds.finite?
        s.loop_range = SampleLoop.new(start_seconds, end_seconds)
      end
      self
    end

    def with_volume(vol : Float32) : self
      if s = @sample
        s.volume = Math.max(vol, 0.0_f32)
      end
      self
    end

    def with_pan(p : Float32) : self
      if s = @sample
        s.pan = p.clamp(-1.0_f32, 1.0_f32)
      end
      self
    end

    def with_envelope(env : SampleEnvelope) : self
      if s = @sample
        s.envelope = env
      end
      self
    end

    def base_frequency : Float32
      case @kind
      when .sample?
        if s = @sample
          s.base_frequency
        else
          @base_note.frequency
        end
      else
        @base_note.frequency
      end
    end

    def audio_context : AudioContext
      case @kind
      when .graph?
        if g = @graph
          g.clone
        else
          AudioContext.new
        end
      when .sample?
        if s = @sample
          s.to_audio_context
        else
          AudioContext.new
        end
      when .synth?
        if sy = @synth
          sy.to_audio_context
        else
          AudioContext.new
        end
      else
        AudioContext.new
      end
    end
  end

  enum AutomationShape
    SetValue
    LinearRamp
    ValueCurve
  end

  struct TimedNoteEvent
    getter start_seconds : Float64
    getter duration_seconds : Float64
    getter note : Note
    getter velocity : Velocity

    def initialize(
      @start_seconds : Float64,
      @duration_seconds : Float64,
      @note : Note,
      @velocity : Velocity = Velocity::MAX,
    )
    end
  end

  struct TimedAutomationEvent
    getter time_seconds : Float64
    getter target : String
    getter shape : AutomationShape
    getter value : Float32
    getter curve_values : Array(Float32)?
    getter duration_seconds : Float64

    def initialize(
      @time_seconds : Float64,
      @target : String,
      @shape : AutomationShape,
      @value : Float32 = 0.0_f32,
      @curve_values : Array(Float32)? = nil,
      @duration_seconds : Float64 = 0.0,
    )
    end
  end

  class TimedTrack
    getter instrument : Instrument
    getter notes : Array(TimedNoteEvent)
    getter automation : Array(TimedAutomationEvent)

    def initialize(@instrument : Instrument)
      @notes = [] of TimedNoteEvent
      @automation = [] of TimedAutomationEvent
    end

    def note_at(
      start_seconds : Float64,
      note : Note,
      duration_seconds : Float64,
      velocity : Velocity = Velocity::MAX,
    ) : self
      @notes << TimedNoteEvent.new(
        Math.max(start_seconds, 0.0),
        Math.max(duration_seconds, 0.0),
        note,
        velocity
      )
      self
    end

    def automation_at(time_seconds : Float64, target : String, value : Float32) : self
      @automation << TimedAutomationEvent.new(time_seconds, target, AutomationShape::SetValue, value: value)
      self
    end

    def linear_ramp_to_value_at(end_seconds : Float64, target : String, value : Float32) : self
      @automation << TimedAutomationEvent.new(end_seconds, target, AutomationShape::LinearRamp, value: value)
      self
    end

    def value_curve_at(
      start_seconds : Float64,
      target : String,
      values : Indexable(Float32),
      duration_seconds : Float64,
    ) : self
      @automation << TimedAutomationEvent.new(
        start_seconds,
        target,
        AutomationShape::ValueCurve,
        curve_values: values.map(&.to_f32),
        duration_seconds: duration_seconds
      )
      self
    end
  end

  struct ScheduledTimedNote
    getter track_id : TrackId
    getter note : NoteEvent

    def initialize(@track_id : TrackId, @note : NoteEvent)
    end
  end

  class ActiveTimedNote
    getter track_id : TrackId
    getter note : NoteEvent
    getter runtime : VoiceRuntime

    def initialize(@track_id : TrackId, @note : NoteEvent)
      @runtime = VoiceRuntime.new
    end
  end

  # Exact-timestamp musical sequence ready for validation, offline rendering,
  # or real-time streaming playback.
  class TimedSequence
    property metadata : SequenceMetadata
    getter tracks : Hash(TrackId, TimedTrack)
    @duration_seconds : Float64?

    def initialize(@metadata : SequenceMetadata = SequenceMetadata.new)
      @tracks = {} of TrackId => TimedTrack
      @duration_seconds = nil
    end

    def with_title(title : String) : self
      @metadata.title = title
      self
    end

    def with_composer(composer : String) : self
      @metadata.composer = composer
      self
    end

    def with_duration(seconds : Float64) : self
      @duration_seconds = Math.max(seconds, 0.0)
      self
    end

    def add_track(id : TrackId, track : TimedTrack) : self
      @tracks[id] = track
      self
    end

    def track(id : TrackId) : TimedTrack?
      @tracks[id]?
    end

    def duration_seconds : Float64
      max_dur = @duration_seconds || 0.0
      @tracks.each_value do |track|
        track.notes.each do |note|
          end_t = note.start_seconds + note.duration_seconds
          max_dur = end_t if end_t > max_dur
        end
        track.automation.each do |auto|
          end_t = auto.shape.value_curve? ? (auto.time_seconds + auto.duration_seconds) : auto.time_seconds
          max_dur = end_t if end_t > max_dur
        end
      end
      max_dur
    end

    def validate : Nil
      @tracks.each do |tid, track|
        validate_track_internal(tid, track)
      end
    end

    def validate_track(track_id : TrackId) : Nil
      if track = @tracks[track_id]?
        validate_track_internal(track_id, track)
      end
    end

    def render_offline(sample_rate : Int32 = 44_100) : AudioBuffer
      render_sequence_offline(nil, sample_rate)
    end

    def try_render_offline(sample_rate : Int32 = 44_100) : AudioBuffer
      validate
      render_offline(sample_rate)
    end

    def render_track_offline(track_id : TrackId, sample_rate : Int32 = 44_100) : AudioBuffer
      render_sequence_offline(track_id, sample_rate)
    end

    def try_render_track_offline(track_id : TrackId, sample_rate : Int32 = 44_100) : AudioBuffer
      validate_track(track_id)
      render_track_offline(track_id, sample_rate)
    end

    def renderer(sample_rate : Int32 = 48_000, track_id : TrackId? = nil) : SequencerAudioRenderer
      SequencerAudioRenderer.new(self, sample_rate, track_id)
    end

    def compile_tracks(track_id : TrackId? = nil) : Hash(TrackId, CompiledGraph)
      compiled = {} of TrackId => CompiledGraph
      @tracks.each do |cid, track|
        next if track_id && cid != track_id

        graph = track.instrument.audio_context
        track.automation.each { |auto| graph.schedule_named_param_automation(auto) }
        compiled[cid] = graph.compile
      end
      compiled
    end

    def note_schedule(track_id : TrackId? = nil) : Array(ScheduledTimedNote)
      scheduled = [] of ScheduledTimedNote
      @tracks.each do |cid, track|
        next if track_id && cid != track_id

        base_freq = track.instrument.base_frequency
        track.notes.each do |note|
          scheduled << ScheduledTimedNote.new(
            cid,
            NoteEvent.new(note.start_seconds, note.duration_seconds, note.note.frequency, base_freq, note.velocity.value)
          )
        end
      end
      scheduled.sort_by!(&.note.start_seconds)
      scheduled
    end

    private def validate_track_internal(track_id : TrackId, track : TimedTrack) : Nil
      graph = track.instrument.audio_context
      track.automation.each do |auto|
        graph.validate_sequencer_automation_target(track_id, auto)
      end
    end

    private def render_sequence_offline(track_id : TrackId?, sample_rate : Int32) : AudioBuffer
      rate = Math.max(sample_rate, 1)
      frame_count = (Math.max(duration_seconds, 0.0) * rate.to_f64).ceil.to_i
      renderer_inst = SequencerAudioRenderer.new(self, rate, track_id)
      return AudioBuffer.build_unchecked(rate, 0, [Slice(Float32).empty, Slice(Float32).empty]) if frame_count <= 0

      left = Slice(Float32).new(frame_count, 0.0_f32)
      right = Slice(Float32).new(frame_count, 0.0_f32)
      chunk = Slice(Float32).new(RENDER_QUANTUM_SIZE * 2, 0.0_f32)
      written = 0

      while written < frame_count
        want = Math.min(frame_count - written, RENDER_QUANTUM_SIZE)
        slice = chunk[0, want * 2]
        got = renderer_inst.render(slice, rate)
        break if got <= 0

        got.times do |i|
          left[written + i] = slice[i * 2]
          right[written + i] = slice[i * 2 + 1]
        end
        written += got
      end

      AudioBuffer.build_unchecked(rate, frame_count, [left, right])
    end
  end

  # Streaming quantum renderer for `TimedSequence`.
  class SequencerAudioRenderer < AudioRenderer
    getter sample_rate : Int32
    getter elapsed_seconds : Float64 = 0.0
    @sequence : TimedSequence
    @track_id : TrackId?
    @compiled_tracks : Hash(TrackId, CompiledGraph)
    @scheduled_notes : Array(ScheduledTimedNote)
    @next_scheduled_note : Int32 = 0
    @active_notes : Array(ActiveTimedNote)
    @total_duration : Float64

    def initialize(@sequence : TimedSequence, sample_rate : Int32 = 48_000, @track_id : TrackId? = nil)
      @sample_rate = Math.max(sample_rate, 1)
      @compiled_tracks = @sequence.compile_tracks(@track_id)
      @scheduled_notes = @sequence.note_schedule(@track_id)
      @active_notes = [] of ActiveTimedNote
      @total_duration = @sequence.duration_seconds
    end

    def finished? : Bool
      super || @elapsed_seconds >= @total_duration
    end

    def render(output : Slice(Float32), sample_rate : Int32 = @sample_rate) : Int32
      total_frames = output.size // 2
      return 0 if total_frames <= 0 || @stopped

      rate = sample_rate > 0 ? sample_rate : @sample_rate
      sample_dt = 1.0 / rate.to_f64
      offset = 0

      while offset < total_frames
        q_frames = Math.min(total_frames - offset, RENDER_QUANTUM_SIZE)
        frames = render_quantum(@elapsed_seconds, sample_dt, q_frames)
        q_frames.times do |i|
          idx = (offset + i) * 2
          output[idx] = frames[i].left
          output[idx + 1] = frames[i].right
        end
        @elapsed_seconds += sample_dt * q_frames.to_f64
        offset += q_frames
      end

      total_frames
    end

    private def render_quantum(quantum_start : Float64, sample_dt : Float64, frames : Int32) : Array(StereoFrame)
      count = Math.min(frames, RENDER_QUANTUM_SIZE)
      rendered = Array(StereoFrame).new(count, StereoFrame::ZERO)
      return rendered if @stopped

      live_gain = Math.max(@gain, 0.0_f32)
      frame_offset = 0

      while frame_offset < count
        segment_start = quantum_start + frame_offset.to_f64 * sample_dt
        activate_notes_at(segment_start)
        prune_inactive_notes(segment_start)

        next_boundary = compute_next_boundary(segment_start, quantum_start, sample_dt, count)
        segment_end = Math.min(Math.max(next_boundary, frame_offset + 1), count)
        segment_frames = segment_end - frame_offset

        mix_active_notes(rendered, frame_offset, segment_start, sample_dt, segment_frames)
        frame_offset = segment_end
      end

      if live_gain != 1.0_f32
        count.times { |i| rendered[i] = rendered[i] * live_gain }
      end
      rendered
    end

    private def activate_notes_at(segment_start : Float64) : Nil
      while @next_scheduled_note < @scheduled_notes.size
        sched = @scheduled_notes[@next_scheduled_note]
        break if sched.note.start_seconds > segment_start

        if sched.note.active_at?(segment_start)
          @active_notes << ActiveTimedNote.new(sched.track_id, sched.note)
        end
        @next_scheduled_note += 1
      end
    end

    private def prune_inactive_notes(segment_start : Float64) : Nil
      @active_notes.select! do |active|
        (@track_id.nil? || active.track_id == @track_id) && active.note.active_at?(segment_start)
      end
    end

    private def compute_next_boundary(
      segment_start : Float64,
      quantum_start : Float64,
      sample_dt : Float64,
      frames : Int32,
    ) : Int32
      boundary = frames
      if @next_scheduled_note < @scheduled_notes.size
        next_start = @scheduled_notes[@next_scheduled_note].note.start_seconds
        if next_start > segment_start
          boundary = Math.min(boundary, DSP.frame_index_for_time(next_start, quantum_start, sample_dt, frames))
        end
      end
      @active_notes.each do |active|
        note_end = active.note.start_seconds + active.note.duration_seconds
        if note_end > segment_start
          boundary = Math.min(boundary, DSP.frame_index_for_time(note_end, quantum_start, sample_dt, frames))
        end
      end
      boundary
    end

    private def mix_active_notes(
      rendered : Array(StereoFrame),
      frame_offset : Int32,
      segment_start : Float64,
      sample_dt : Float64,
      segment_frames : Int32,
    ) : Nil
      @active_notes.each do |active|
        compiled = @compiled_tracks[active.track_id]?
        next unless compiled

        note_frames = compiled.render_note_quantum(
          active.note, segment_start, sample_dt, segment_frames, active.runtime
        )
        segment_frames.times do |i|
          rendered[frame_offset + i] = rendered[frame_offset + i] + note_frames[i]
        end
      end
    end
  end

  # Piecewise-constant tempo map converting grid indices (ticks/steps) to seconds.
  class TempoMap
    getter steps_per_beat : Int32
    getter tempo_events : Array(Tuple(UInt64, Float64))

    def initialize(steps_per_beat : Int32)
      @steps_per_beat = Math.max(steps_per_beat, 1)
      @tempo_events = [{0_u64, 120.0}]
    end

    def tempo_at(index : UInt64, bpm : Float64) : Nil
      valid_bpm = bpm.finite? && bpm > 0.0 ? bpm : 120.0
      existing_idx = @tempo_events.index { |event| event[0] == index }
      if existing_idx
        @tempo_events[existing_idx] = {index, valid_bpm}
      else
        @tempo_events << {index, valid_bpm}
        @tempo_events.sort_by! { |event| event[0] }
      end
    end

    def bpm_at(index : UInt64) : Float64
      current = 120.0
      @tempo_events.each do |event|
        break if event[0] > index

        current = event[1]
      end
      current
    end

    def seconds_at(index : UInt64) : Float64
      seconds_between(0_u64, index)
    end

    def seconds_between(start_index : UInt64, end_index : UInt64) : Float64
      return 0.0 if end_index <= start_index

      seconds = 0.0
      cursor = start_index
      bpm = bpm_at(start_index)

      @tempo_events.each do |ev_idx, ev_bpm|
        next if ev_idx <= start_index
        break if ev_idx >= end_index

        seconds += segment_seconds(cursor, ev_idx, bpm)
        cursor = ev_idx
        bpm = ev_bpm
      end

      seconds + segment_seconds(cursor, end_index, bpm)
    end

    private def segment_seconds(start_index : UInt64, end_index : UInt64, bpm : Float64) : Float64
      steps = end_index > start_index ? (end_index - start_index).to_f64 : 0.0
      beats = steps / @steps_per_beat.to_f64
      beats * 60.0 / bpm
    end
  end

  struct IndexedNoteEvent
    getter start_index : UInt64
    getter duration_indices : UInt64
    getter note : Note
    getter velocity : Velocity

    def initialize(
      @start_index : UInt64,
      @duration_indices : UInt64,
      @note : Note,
      @velocity : Velocity = Velocity::MAX,
    )
    end
  end

  struct IndexedAutomationEvent
    getter index : UInt64
    getter target : String
    getter shape : AutomationShape
    getter value : Float32
    getter curve_values : Array(Float32)?
    getter duration_indices : UInt64

    def initialize(
      @index : UInt64,
      @target : String,
      @shape : AutomationShape,
      @value : Float32 = 0.0_f32,
      @curve_values : Array(Float32)? = nil,
      @duration_indices : UInt64 = 0_u64,
    )
    end
  end

  class IndexedTrack
    getter instrument : Instrument
    getter notes : Array(IndexedNoteEvent)
    getter automation : Array(IndexedAutomationEvent)

    def initialize(@instrument : Instrument)
      @notes = [] of IndexedNoteEvent
      @automation = [] of IndexedAutomationEvent
    end

    def note(start_index : UInt64, note : Note, duration_indices : UInt64) : self
      note_with_velocity(start_index, note, duration_indices, Velocity::MAX)
    end

    def note_with_velocity(
      start_index : UInt64,
      note : Note,
      duration_indices : UInt64,
      velocity : Velocity,
    ) : self
      @notes << IndexedNoteEvent.new(start_index, duration_indices, note, velocity)
      self
    end

    def automation_at(index : UInt64, target : String, value : Float32) : self
      @automation << IndexedAutomationEvent.new(index, target, AutomationShape::SetValue, value: value)
      self
    end

    def linear_ramp_to_value_at_index(end_index : UInt64, target : String, value : Float32) : self
      @automation << IndexedAutomationEvent.new(end_index, target, AutomationShape::LinearRamp, value: value)
      self
    end

    def value_curve_at_index(
      start_index : UInt64,
      target : String,
      values : Indexable(Float32),
      duration_indices : UInt64,
    ) : self
      @automation << IndexedAutomationEvent.new(
        start_index,
        target,
        AutomationShape::ValueCurve,
        curve_values: values.map(&.to_f32),
        duration_indices: duration_indices
      )
      self
    end
  end

  # Tempo-mapped grid sequence that resolves into a `TimedSequence`.
  class IndexedSequence
    property metadata : SequenceMetadata
    getter tempo_map : TempoMap
    getter tracks : Hash(TrackId, IndexedTrack)

    def initialize(steps_per_beat : Int32 = 4)
      @metadata = SequenceMetadata.new
      @tempo_map = TempoMap.new(steps_per_beat)
      @tracks = {} of TrackId => IndexedTrack
    end

    def with_title(title : String) : self
      @metadata.title = title
      self
    end

    def with_composer(composer : String) : self
      @metadata.composer = composer
      self
    end

    def tempo_at(index : UInt64, bpm : Float64) : self
      @tempo_map.tempo_at(index, bpm)
      self
    end

    def add_track(id : TrackId, track : IndexedTrack) : self
      @tracks[id] = track
      self
    end

    def track(id : TrackId) : IndexedTrack?
      @tracks[id]?
    end

    def resolve : TimedSequence
      timed = TimedSequence.new(@metadata)
      @tracks.each do |tid, track|
        timed_track = TimedTrack.new(track.instrument)
        track.notes.each do |note|
          start_s = @tempo_map.seconds_at(note.start_index)
          dur_s = @tempo_map.seconds_between(note.start_index, note.start_index + note.duration_indices)
          timed_track.note_at(start_s, note.note, dur_s, note.velocity)
        end
        track.automation.each do |auto|
          resolve_automation(timed_track, auto)
        end
        timed.add_track(tid, timed_track)
      end
      timed
    end

    private def resolve_automation(timed_track : TimedTrack, a : IndexedAutomationEvent) : Nil
      time_s = @tempo_map.seconds_at(a.index)
      case a.shape
      when .set_value?
        timed_track.automation_at(time_s, a.target, a.value)
      when .linear_ramp?
        timed_track.linear_ramp_to_value_at(time_s, a.target, a.value)
      when .value_curve?
        if vals = a.curve_values
          dur_s = @tempo_map.seconds_between(a.index, a.index + a.duration_indices)
          timed_track.value_curve_at(time_s, a.target, vals, dur_s)
        end
      end
    end
  end
end

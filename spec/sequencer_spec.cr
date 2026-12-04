require "./spec_helper"

private def constant_instrument(value : Float32) : MelodyBay::Instrument
  graph = MelodyBay::AudioContext.new
  src = graph.create_constant_source(value)
  gain = graph.create_gain(1.0_f32)
  graph.label_node(gain, "output")
  graph.connect(src, gain)
  graph.connect(gain, graph.destination)
  MelodyBay::Instrument.graph(graph)
end

describe "MelodyBay Sequencer" do
  it "exposes Note midi, frequency, and name helpers" do
    a4 = MelodyBay::Note.from_midi(69)
    c4 = MelodyBay::Note.from_midi(60)
    a4.midi.should eq(69_u8)
    a4.frequency.should be_close(440.0_f32, 0.001_f32)
    a4.name.should eq("A4")
    c4.name.should eq("C4")
  end

  it "resolves IndexedSequence tempo changes to exact TimedSequence timestamps" do
    seq = MelodyBay::IndexedSequence.new(4)
      .with_title("Tempo Test")
      .with_composer("Garnet")
    seq.tempo_at(0_u64, 120.0)
    seq.tempo_at(4_u64, 60.0)

    lead = MelodyBay::IndexedTrack.new(constant_instrument(0.5_f32))
      .note(0_u64, MelodyBay::Note.from_midi(60), 4_u64)
      .note(4_u64, MelodyBay::Note.from_midi(64), 4_u64)
    seq.add_track(MelodyBay::TrackId.named("lead"), lead)

    timed = seq.resolve
    timed.metadata.title.should eq("Tempo Test")
    timed.metadata.composer.should eq("Garnet")

    track = timed.track(MelodyBay::TrackId.named("lead"))
    track.should_not be_nil
    if track
      track.notes[0].start_seconds.should be_close(0.0, 0.0001)
      track.notes[0].duration_seconds.should be_close(0.5, 0.0001)
      track.notes[1].start_seconds.should be_close(0.5, 0.0001)
      track.notes[1].duration_seconds.should be_close(1.0, 0.0001)
    end
  end

  it "validates automation targets, values, times, and durations" do
    seq = MelodyBay::TimedSequence.new
    bad_target = MelodyBay::TimedTrack.new(constant_instrument(1.0_f32))
      .automation_at(0.1, "missing.gain", 0.5_f32)
    seq.add_track(MelodyBay::TrackId.named("bad"), bad_target)

    expect_raises(MelodyBay::SequencerValidationError) do
      seq.validate
    end

    valid_seq = MelodyBay::TimedSequence.new
    good_track = MelodyBay::TimedTrack.new(constant_instrument(1.0_f32))
      .note_at(0.0, MelodyBay::Note.from_midi(69), 0.5)
      .automation_at(0.25, "output.gain", 0.25_f32)
    valid_seq.add_track(MelodyBay::TrackId.named("good"), good_track)
    valid_seq.validate
  end

  it "renders multi-track and single-track TimedSequences offline and to Garnet::Audio::Sound" do
    lead_id = MelodyBay::TrackId.named("lead")
    bass_id = MelodyBay::TrackId.named("bass")
    seq = MelodyBay::TimedSequence.new
      .add_track(
        lead_id,
        MelodyBay::TimedTrack.new(constant_instrument(0.25_f32))
          .note_at(0.0, MelodyBay::Note.from_midi(69), 0.25)
      )
      .add_track(
        bass_id,
        MelodyBay::TimedTrack.new(constant_instrument(0.5_f32))
          .note_at(0.0, MelodyBay::Note.from_midi(57), 0.25)
      )

    lead_buf = seq.render_track_offline(lead_id, 8_000)
    full_buf = seq.render_offline(8_000)
    lead_buf.channel_data(0)[10].should be_close(0.25_f32, 0.001_f32)
    full_buf.channel_data(0)[10].should be_close(0.75_f32, 0.001_f32)

    sound = seq.to_sound(8_000)
    sound.frames.should eq(2_000)
    sound.samples[20].should be_close(0.75_f32, 0.001_f32)
  end

  it "renders Synth and Sample instruments with track-global automation" do
    seq = MelodyBay::TimedSequence.new
    synth_track = MelodyBay::TimedTrack.new(MelodyBay::Instrument.synth(MelodyBay::Waveform::Triangle))
      .note_at(0.0, MelodyBay::Note.from_midi(60), 0.25)
      .note_at(0.25, MelodyBay::Note.from_midi(64), 0.25)
    seq.add_track(MelodyBay::TrackId.named("synth"), synth_track)

    sample = MelodyBay::AudioBuffer.from_mono(8_000, [1.0_f32, 0.5_f32, -0.5_f32, 0.0_f32])
    sample_track = MelodyBay::TimedTrack.new(MelodyBay::Instrument.sample(sample, MelodyBay::Note.from_midi(60)))
      .note_at(0.0, MelodyBay::Note.from_midi(60), 0.1)
      .note_at(0.2, MelodyBay::Note.from_midi(60), 0.1)
    seq.add_track(MelodyBay::TrackId.named("sample"), sample_track)

    rendered = seq.render_offline(8_000)
    rms_of(rendered.channel_data(0)).should be > 0.05_f32

    # Streaming renderer matches offline render
    renderer = seq.renderer(8_000)
    output = Slice(Float32).new(rendered.length * 2, 0.0_f32)
    frames = renderer.render(output, 8_000)
    frames.should eq(rendered.length)
    renderer.finished?.should be_true
    output[100 * 2].should be_close(rendered.channel_data(0)[100], 0.0001_f32)
  end

  it "transposes pitched oscillators from base_note and supports indexed automation targets" do
    graph = MelodyBay::AudioContext.new
    osc = graph.create_oscillator(MelodyBay::Waveform::Sine)
    osc.frequency.set_value(1.0_f32)
    g1 = graph.create_gain(1.0_f32)
    g2 = graph.create_gain(1.0_f32)
    graph.connect(osc, g1)
    graph.connect(g1, g2)
    graph.connect(g2, graph.destination)

    # Note A5 (81) is one octave above base A4 (69), so 1 Hz becomes 2 Hz
    seq = MelodyBay::TimedSequence.new.add_track(
      MelodyBay::TrackId.default,
      MelodyBay::TimedTrack.new(MelodyBay::Instrument.graph(graph, MelodyBay::Note.from_midi(69)))
        .note_at(0.0, MelodyBay::Note.from_midi(81), 0.5)
        .automation_at(0.0, "gain#1", 0.5_f32)
    )
    seq.validate

    rendered = seq.render_offline(8)
    # At sample 1 (t=0.125s), 2 Hz sine is at phase 0.25 -> 1.0 * 0.5 gain = 0.5
    rendered.channel_data(0)[0].should be_close(0.0_f32, 0.001_f32)
    rendered.channel_data(0)[1].should be_close(0.5_f32, 0.01_f32)
  end
end

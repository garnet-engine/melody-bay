require "./spec_helper"

private def trim_sequence(sequence : MelodyBay::TimedSequence, max_seconds : Float64) : MelodyBay::TimedSequence
  trimmed = MelodyBay::TimedSequence.new(sequence.metadata).with_duration(max_seconds)
  sequence.tracks.each do |tid, track|
    new_track = MelodyBay::TimedTrack.new(track.instrument)
    track.notes.each do |note|
      next if note.start_seconds >= max_seconds

      dur = Math.min(note.duration_seconds, max_seconds - note.start_seconds)
      new_track.note_at(note.start_seconds, note.note, dur, note.velocity) if dur > 0.0
    end
    track.automation.each do |auto|
      next if auto.time_seconds >= max_seconds

      case auto.shape
      when .set_value?
        new_track.automation_at(auto.time_seconds, auto.target, auto.value)
      when .linear_ramp?
        new_track.linear_ramp_to_value_at(auto.time_seconds, auto.target, auto.value)
      when .value_curve?
        if vals = auto.curve_values
          new_track.value_curve_at(auto.time_seconds, auto.target, vals, auto.duration_seconds)
        end
      end
    end
    trimmed.add_track(tid, new_track)
  end
  trimmed
end

private def build_midi_chunk(tag : String, payload : Array(UInt8)) : Array(UInt8)
  buf = [] of UInt8
  tag.each_byte { |byte| buf << byte }
  len = payload.size
  buf << ((len >> 24) & 0xff).to_u8
  buf << ((len >> 16) & 0xff).to_u8
  buf << ((len >> 8) & 0xff).to_u8
  buf << (len & 0xff).to_u8
  buf.concat(payload)
  buf
end

describe "MelodyBay Importers" do
  describe "Synthetic MIDI import" do
    it "imports format 0 running status, tempo, sustain, controllers, and IO overload" do
      hdr = build_midi_chunk("MThd", [0x00_u8, 0x00_u8, 0x00_u8, 0x01_u8, 0x00_u8, 0x60_u8])
      trk = build_midi_chunk("MTrk", [
        0x00_u8, 0xff_u8, 0x51_u8, 0x03_u8, 0x07_u8, 0xa1_u8, 0x20_u8, # 120 BPM
        0x00_u8, 0xc0_u8, 0x05_u8,                                     # Program 5
        0x00_u8, 0xb0_u8, 0x07_u8, 0x60_u8,                            # Volume CC 7
        0x00_u8, 0x90_u8, 0x3c_u8, 0x40_u8,                            # Note On C4 vel 64
        0x60_u8, 0x3c_u8, 0x00_u8,                                     # Running status Note Off
        0x00_u8, 0xff_u8, 0x2f_u8, 0x00_u8,                            # End of track
      ])
      bytes = Bytes.new((hdr + trk).size) { |i| (hdr + trk)[i] }

      imported = MelodyBay.import_midi(IO::Memory.new(bytes))
      imported.source_format.should eq(MelodyBay::ImportedFormat::Midi)
      imported.sequence.tempo_map.steps_per_beat.should eq(96)
      imported.sequence.tempo_map.bpm_at(0_u64).should be_close(120.0, 0.01)

      track = imported.sequence.track(MelodyBay::TrackId.named("midi-ch01-program005"))
      track.should_not be_nil
      if track
        track.notes.size.should eq(1)
        track.notes[0].note.should eq(MelodyBay::Note.from_midi(60))
        track.notes[0].duration_indices.should eq(96_u64)
        track.automation.any? { |auto| auto.target == "gain" }.should be_true
      end
    end

    it "handles sustain pedal, RPN pitch bend range, overlapping notes, metadata, and warnings" do
      hdr = build_midi_chunk("MThd", [0x00_u8, 0x00_u8, 0x00_u8, 0x01_u8, 0x00_u8, 0x60_u8])
      trk = build_midi_chunk("MTrk", [
        # Track name "Song"
        0x00_u8, 0xff_u8, 0x03_u8, 0x04_u8, 'S'.ord.to_u8, 'o'.ord.to_u8, 'n'.ord.to_u8, 'g'.ord.to_u8,
        # RPN 0,0 = 12 semitones + max pitch bend up
        0x00_u8, 0xb0_u8, 0x65_u8, 0x00_u8,
        0x00_u8, 0xb0_u8, 0x64_u8, 0x00_u8,
        0x00_u8, 0xb0_u8, 0x06_u8, 0x0c_u8,
        0x00_u8, 0xe0_u8, 0x7f_u8, 0x7f_u8,
        # Sustain down + Note On + Note Off + Sustain up
        0x00_u8, 0xb0_u8, 0x40_u8, 0x7f_u8,
        0x00_u8, 0x90_u8, 0x3c_u8, 0x50_u8,
        0x30_u8, 0x80_u8, 0x3c_u8, 0x00_u8,
        0x60_u8, 0xb0_u8, 0x40_u8, 0x00_u8,
        # Channel pressure (dropped controller warning)
        0x00_u8, 0xd0_u8, 0x40_u8,
        0x00_u8, 0xff_u8, 0x2f_u8, 0x00_u8,
      ])
      raw = hdr + trk
      bytes = Bytes.new(raw.size) { |i| raw[i] }

      imported = MelodyBay.import_midi(bytes)
      imported.metadata.title.should eq("Song")
      imported.warnings.any?(&.kind.dropped_controller_or_automation?).should be_true

      track = imported.sequence.track(MelodyBay::TrackId.named("midi-ch01-program000"))
      track.should_not be_nil
      if track
        track.notes.size.should eq(1)
        # Held by sustain pedal until tick 0x30 + 0x60 = 144
        track.notes[0].duration_indices.should eq(144_u64)
        pb = track.automation.find { |auto| auto.target == "playback_rate" }
        pb.should_not be_nil
        pb.value.should be_close(2.0_f32, 0.01_f32) if pb
      end
    end

    it "rejects invalid headers for MIDI, MOD, and XM" do
      bad = "NOT_A_SONG".to_slice
      expect_raises(MelodyBay::ImportError) { MelodyBay.import_midi(bad) }
      expect_raises(MelodyBay::ImportError) { MelodyBay.import_mod(bad) }
      expect_raises(MelodyBay::ImportError) { MelodyBay.import_xm(bad) }
    end
  end

  describe "Real music fixtures" do
    it "imports and renders bach_wtk1_prelude1.mid with non-silent audio and low DC offset" do
      path = File.join(__DIR__, "fixtures", "bach_wtk1_prelude1.mid")
      bytes = File.read(path).to_slice
      imported = MelodyBay.import_midi(bytes)

      imported.source_format.should eq(MelodyBay::ImportedFormat::Midi)
      imported.sequence.tracks.empty?.should be_false

      trimmed = trim_sequence(imported.sequence.resolve, 2.0)
      rendered = trimmed.render_offline(22_050)
      left = rendered.channel_data(0)
      left.size.should eq(44_100)
      rms_of(left).should be > 0.01_f32
      mean_of(left).abs.should be < 0.005_f32

      # Verify streaming renderer parity
      stream = trimmed.renderer(22_050)
      output = Slice(Float32).new(left.size * 2, 0.0_f32)
      stream.render(output, 22_050).should eq(left.size)
      stream_left = Array(Float32).new(left.size) { |i| output[i * 2] }
      (rms_of(left) - rms_of(stream_left)).abs.should be < 0.0005_f32
    end

    it "imports and renders elektric_funk.mod into valid non-silent Garnet::Audio::Sound" do
      path = File.join(__DIR__, "fixtures", "elektric_funk.mod")
      imported = File.open(path) { |io| MelodyBay.import_mod(io) }

      imported.source_format.should eq(MelodyBay::ImportedFormat::Mod)
      imported.sequence.tracks.empty?.should be_false

      trimmed = trim_sequence(imported.sequence.resolve, 2.0)
      rendered = trimmed.render_offline(22_050)
      rms_of(rendered.channel_data(0)).should be > 0.01_f32

      sound = rendered.to_sound
      sound.frames.should eq(rendered.length)
      sound.sample_rate.should eq(22_050)
    end

    it "imports and renders ober1.xm into valid non-silent stereo audio" do
      path = File.join(__DIR__, "fixtures", "ober1.xm")
      imported = File.open(path) { |io| MelodyBay.import_xm(io) }

      imported.source_format.should eq(MelodyBay::ImportedFormat::Xm)
      imported.sequence.tracks.empty?.should be_false

      trimmed = trim_sequence(imported.sequence.resolve, 2.0)
      rendered = trimmed.render_offline(22_050)
      rms_of(rendered.channel_data(0)).should be > 0.01_f32
      rms_of(rendered.channel_data(1)).should be > 0.01_f32
    end
  end
end

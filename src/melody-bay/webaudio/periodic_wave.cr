module MelodyBay
  # Custom periodic waveform built from real (cosine) and imaginary (sine)
  # Fourier coefficients, normalized to a wavetable.
  class PeriodicWave
    WAVETABLE_SIZE = 2048

    getter real : Array(Float32)
    getter imag : Array(Float32)
    getter wavetable : Slice(Float32)

    def initialize(
      real : Indexable(Float32),
      imag : Indexable(Float32),
      disable_normalization : Bool = false,
    )
      if real.size != imag.size || real.size < 2 ||
         real.any? { |coeff| !coeff.finite? } || imag.any? { |coeff| !coeff.finite? }
        raise GraphError.new(GraphError::Kind::InvalidPeriodicWave)
      end

      @real = real.map(&.to_f32)
      @imag = imag.map(&.to_f32)
      @real[0] = 0.0_f32
      @imag[0] = 0.0_f32

      table = Slice(Float32).new(WAVETABLE_SIZE, 0.0_f32)
      peak = build_table(table)

      if !disable_normalization && peak > Float32::EPSILON
        inv_peak = 1.0_f32 / peak
        @real.map! { |coeff| coeff * inv_peak }
        @imag.map! { |coeff| coeff * inv_peak }
        table.size.times { |i| table[i] *= inv_peak }
      end

      @wavetable = table
    end

    def sample_phase(phase : Float32) : Float32
      wrapped = phase - phase.floor
      pos = wrapped * WAVETABLE_SIZE
      idx0 = pos.to_i % WAVETABLE_SIZE
      idx1 = (idx0 + 1) % WAVETABLE_SIZE
      frac = pos - pos.floor
      @wavetable[idx0] + (@wavetable[idx1] - @wavetable[idx0]) * frac
    end

    def ==(other : self) : Bool
      @real == other.real && @imag == other.imag
    end

    private def build_table(table : Slice(Float32)) : Float32
      harmonic_count = @real.size
      peak = 0.0_f32
      WAVETABLE_SIZE.times do |i|
        phase = TAU_F32 * (i.to_f32 / WAVETABLE_SIZE.to_f32)
        sample = 0.0_f32
        (1...harmonic_count).each do |harmonic|
          angle = phase * harmonic.to_f32
          sample += @real[harmonic] * Math.cos(angle) + @imag[harmonic] * Math.sin(angle)
        end
        table[i] = sample
        abs_sample = sample.abs.to_f32
        peak = abs_sample if abs_sample > peak
      end
      peak
    end
  end
end

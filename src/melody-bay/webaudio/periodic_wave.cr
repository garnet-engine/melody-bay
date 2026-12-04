module MelodyBay
  # Custom or standard band-limited periodic waveform built from real (cosine)
  # and imaginary (sine) Fourier coefficients with octave-band-limited mipmap
  # wavetables to prevent aliasing up to Nyquist (W3C WebAudio §1.27 & §1.29).
  class PeriodicWave
    WAVETABLE_SIZE = 2048
    MAX_HARMONICS  = WAVETABLE_SIZE // 2

    getter real : Array(Float32)
    getter imag : Array(Float32)
    getter wavetable : Slice(Float32)
    @mipmaps : Array(Tuple(Int32, Slice(Float32)))

    @@standard_square : PeriodicWave? = nil
    @@standard_sawtooth : PeriodicWave? = nil
    @@standard_triangle : PeriodicWave? = nil

    def self.standard_square : PeriodicWave
      @@standard_square ||= begin
        n = MAX_HARMONICS
        real = Array(Float32).new(n, 0.0_f32)
        imag = Array(Float32).new(n) do |k|
          if k == 0 || k.even?
            0.0_f32
          else
            (4.0 / (Math::PI * k.to_f64)).to_f32
          end
        end
        new(real, imag, disable_normalization: true)
      end
    end

    def self.standard_sawtooth : PeriodicWave
      @@standard_sawtooth ||= begin
        n = MAX_HARMONICS
        real = Array(Float32).new(n, 0.0_f32)
        imag = Array(Float32).new(n) do |k|
          if k == 0
            0.0_f32
          else
            # W3C §1.27.3 sawtooth: b_n = (-1)^(n+1) * 2 / (pi * n)
            sign = k.odd? ? 1.0 : -1.0
            (sign * 2.0 / (Math::PI * k.to_f64)).to_f32
          end
        end
        new(real, imag, disable_normalization: true)
      end
    end

    def self.standard_triangle : PeriodicWave
      @@standard_triangle ||= begin
        n = MAX_HARMONICS
        real = Array(Float32).new(n, 0.0_f32)
        imag = Array(Float32).new(n) do |k|
          if k == 0 || k.even?
            0.0_f32
          else
            sign = (((k - 1) // 2).even? ? 1.0 : -1.0)
            (sign * 8.0 / (Math::PI * Math::PI * k.to_f64 * k.to_f64)).to_f32
          end
        end
        new(real, imag, disable_normalization: true)
      end
    end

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

      max_h = Math.min(@real.size - 1, MAX_HARMONICS - 1)
      full_table = build_table_fft(max_h)
      peak = table_peak(full_table)

      if !disable_normalization && peak > Float32::EPSILON
        inv_peak = 1.0_f32 / peak
        @real.map! { |coeff| coeff * inv_peak }
        @imag.map! { |coeff| coeff * inv_peak }
        full_table.size.times { |i| full_table[i] *= inv_peak }
      end

      @wavetable = full_table
      @mipmaps = build_mipmaps(max_h, full_table)
    end

    def sample_phase(
      phase : Float32,
      frequency : Float32 = 0.0_f32,
      sample_rate : Float64 = 48_000.0,
    ) : Float32
      table = select_table(frequency, sample_rate)
      return 0.0_f32 if table.nil?

      wrapped = phase - phase.floor
      pos = wrapped * WAVETABLE_SIZE
      idx0 = pos.to_i % WAVETABLE_SIZE
      idx1 = (idx0 + 1) % WAVETABLE_SIZE
      frac = pos - pos.floor
      table[idx0] + (table[idx1] - table[idx0]) * frac
    end

    def ==(other : self) : Bool
      @real == other.real && @imag == other.imag
    end

    private def select_table(frequency : Float32, sample_rate : Float64) : Slice(Float32)?
      abs_freq = frequency.abs.to_f64
      return @wavetable if !abs_freq.finite? || abs_freq <= Float64::EPSILON || sample_rate <= 0.0

      nyquist = sample_rate * 0.5
      return nil if abs_freq >= nyquist

      max_allowed = (nyquist / abs_freq).floor.to_i
      return nil if max_allowed < 1

      # Choose the highest-harmonic mipmap table whose top harmonic is <= max_allowed
      @mipmaps.each do |limit, tbl|
        return tbl if limit <= max_allowed
      end
      @mipmaps.last[1]
    end

    private def build_mipmaps(max_h : Int32, full_table : Slice(Float32)) : Array(Tuple(Int32, Slice(Float32)))
      levels = [{max_h, full_table}]
      limit = 1
      while limit * 2 < max_h
        limit *= 2
      end
      while limit >= 1 && limit < max_h
        levels << {limit, build_table_fft(limit)}
        limit //= 2
      end
      levels
    end

    # Synthesizes a `WAVETABLE_SIZE`-sample wavetable containing harmonics `1..max_harmonic`
    # using an inverse radix-2 FFT:
    #   x[n] = sum_{k=1..M} (real[k]*cos(2*pi*k*n/N) + imag[k]*sin(2*pi*k*n/N))
    private def build_table_fft(max_harmonic : Int32) : Slice(Float32)
      n = WAVETABLE_SIZE
      re = Slice(Float64).new(n, 0.0)
      im = Slice(Float64).new(n, 0.0)

      limit = Math.min(max_harmonic, Math.min(@real.size - 1, MAX_HARMONICS - 1))
      half_n = (n // 2).to_f64
      (1..limit).each do |k|
        # For inverse FFT: x[n] = (1/N) * sum X[k] * e^{+j*2*pi*k*n/N}
        # Conjugate symmetry X[N-k] = conj(X[k]) produces:
        #   2/N * (Re(X[k])*cos - Im(X[k])*sin)
        # So setting Re(X[k]) = (N/2)*real[k], Im(X[k]) = -(N/2)*imag[k] yields exact cosine + sine sum!
        rk = @real[k].to_f64 * half_n
        ik = -@imag[k].to_f64 * half_n
        re[k] = rk
        im[k] = ik
        re[n - k] = rk
        im[n - k] = -ik
      end

      DSP.fft!(re, im, inverse: true)
      Slice(Float32).new(n) { |i| re[i].to_f32 }
    end

    private def table_peak(table : Slice(Float32)) : Float32
      peak = 0.0_f32
      table.each do |sample|
        a = sample.abs.to_f32
        peak = a if a > peak
      end
      peak
    end
  end
end

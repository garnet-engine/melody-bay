module MelodyBay
  # Pure-Crystal DSP building blocks for WebAudio nodes.
  module DSP
    extend self

    struct Complex64
      property real : Float64
      property imag : Float64

      ZERO = new(0.0, 0.0)

      def initialize(@real : Float64 = 0.0, @imag : Float64 = 0.0)
      end

      def self.from_polar(radius : Float64, angle : Float64) : self
        new(radius * Math.cos(angle), radius * Math.sin(angle))
      end

      def magnitude : Float64
        Math.hypot(@real, @imag)
      end

      def +(other : self) : self
        Complex64.new(@real + other.real, @imag + other.imag)
      end

      def -(other : self) : self
        Complex64.new(@real - other.real, @imag - other.imag)
      end

      def *(other : self) : self
        Complex64.new(
          @real * other.real - @imag * other.imag,
          @real * other.imag + @imag * other.real
        )
      end

      def /(other : self) : self
        denom = other.real * other.real + other.imag * other.imag
        Complex64.new(
          (@real * other.real + @imag * other.imag) / denom,
          (@imag * other.real - @real * other.imag) / denom
        )
      end
    end

    # In-place iterative radix-2 Cooley-Tukey FFT.
    def fft!(re : Slice(Float64), im : Slice(Float64), inverse : Bool = false) : Nil
      n = re.size
      return if n <= 1

      # Bit-reversal permutation
      j = 0
      (1...n).each do |i|
        bit = n >> 1
        while (j & bit) != 0
          j ^= bit
          bit >>= 1
        end
        j ^= bit
        if i < j
          re[i], re[j] = re[j], re[i]
          im[i], im[j] = im[j], im[i]
        end
      end

      sign = inverse ? 1.0 : -1.0
      len = 2
      while len <= n
        half = len >> 1
        angle = sign * TAU / len.to_f64
        wlen_re = Math.cos(angle)
        wlen_im = Math.sin(angle)

        i = 0
        while i < n
          w_re = 1.0
          w_im = 0.0
          half.times do |k|
            u_re = re[i + k]
            u_im = im[i + k]
            v_re = re[i + k + half] * w_re - im[i + k + half] * w_im
            v_im = re[i + k + half] * w_im + im[i + k + half] * w_re
            re[i + k] = u_re + v_re
            im[i + k] = u_im + v_im
            re[i + k + half] = u_re - v_re
            im[i + k + half] = u_im - v_im
            next_re = w_re * wlen_re - w_im * wlen_im
            w_im = w_re * wlen_im + w_im * wlen_re
            w_re = next_re
          end
          i += len
        end
        len <<= 1
      end

      if inverse
        inv_n = 1.0 / n.to_f64
        n.times do |idx|
          re[idx] *= inv_n
          im[idx] *= inv_n
        end
      end
    end

    struct BiquadCoefficients
      getter b0 : Float32
      getter b1 : Float32
      getter b2 : Float32
      getter a1 : Float32
      getter a2 : Float32

      def initialize(@b0 : Float32, @b1 : Float32, @b2 : Float32, @a1 : Float32, @a2 : Float32)
      end

      def self.compute(
        kind : BiquadFilterType,
        frequency : Float32,
        q : Float32,
        gain_db : Float32,
        sample_rate : Float64,
      ) : self
        nyquist = Math.max(sample_rate.to_f32 * 0.5_f32, 1.0_f32)
        freq = frequency.clamp(1.0_f32, nyquist * 0.999_f32)
        q_clamped = Math.max(q, 0.0001_f32)
        omega = TAU_F32 * freq / sample_rate.to_f32
        sin_w = Math.sin(omega)
        cos_w = Math.cos(omega)
        alpha = sin_w / (2.0_f32 * q_clamped)
        amp = 10.0_f32 ** (gain_db / 40.0_f32)
        two_sqrt_a_alpha = 2.0_f32 * Math.sqrt(amp) * alpha

        b0, b1, b2, a0, a1, a2 = raw_coefficients(kind, cos_w, alpha, amp, two_sqrt_a_alpha)
        norm = Math.max(a0, Float32::EPSILON)
        new(b0 / norm, b1 / norm, b2 / norm, a1 / norm, a2 / norm)
      end

      def frequency_response(frequency_hz : Float32, sample_rate : Float32) : Tuple(Float32, Float32)
        nyquist = Math.max(sample_rate * 0.5_f32, 1.0_f32)
        unless DSP.valid_frequency_response_input?(frequency_hz, nyquist)
          return {Float32::NAN, Float32::NAN}
        end

        omega = TAU_F32 * frequency_hz / Math.max(sample_rate, 1.0_f32)
        z1_re = Math.cos(omega)
        z1_im = -Math.sin(omega)
        z2_re = Math.cos(2.0_f32 * omega)
        z2_im = -Math.sin(2.0_f32 * omega)

        num_re = @b0 + @b1 * z1_re + @b2 * z2_re
        num_im = @b1 * z1_im + @b2 * z2_im
        den_re = 1.0_f32 + @a1 * z1_re + @a2 * z2_re
        den_im = @a1 * z1_im + @a2 * z2_im

        DSP.complex_ratio_polar(num_re, num_im, den_re, den_im)
      end

      private def self.raw_coefficients(
        kind : BiquadFilterType,
        cos_w : Float32,
        alpha : Float32,
        amp : Float32,
        two_sqrt_a_alpha : Float32,
      ) : Tuple(Float32, Float32, Float32, Float32, Float32, Float32)
        case kind
        when .lowpass?
          {(1.0_f32 - cos_w) * 0.5_f32, 1.0_f32 - cos_w, (1.0_f32 - cos_w) * 0.5_f32,
           1.0_f32 + alpha, -2.0_f32 * cos_w, 1.0_f32 - alpha}
        when .highpass?
          {(1.0_f32 + cos_w) * 0.5_f32, -(1.0_f32 + cos_w), (1.0_f32 + cos_w) * 0.5_f32,
           1.0_f32 + alpha, -2.0_f32 * cos_w, 1.0_f32 - alpha}
        when .bandpass?
          {alpha, 0.0_f32, -alpha, 1.0_f32 + alpha, -2.0_f32 * cos_w, 1.0_f32 - alpha}
        when .lowshelf?
          {amp * ((amp + 1.0_f32) - (amp - 1.0_f32) * cos_w + two_sqrt_a_alpha),
           2.0_f32 * amp * ((amp - 1.0_f32) - (amp + 1.0_f32) * cos_w),
           amp * ((amp + 1.0_f32) - (amp - 1.0_f32) * cos_w - two_sqrt_a_alpha),
           (amp + 1.0_f32) + (amp - 1.0_f32) * cos_w + two_sqrt_a_alpha,
           -2.0_f32 * ((amp - 1.0_f32) + (amp + 1.0_f32) * cos_w),
           (amp + 1.0_f32) + (amp - 1.0_f32) * cos_w - two_sqrt_a_alpha}
        when .highshelf?
          {amp * ((amp + 1.0_f32) + (amp - 1.0_f32) * cos_w + two_sqrt_a_alpha),
           -2.0_f32 * amp * ((amp - 1.0_f32) + (amp + 1.0_f32) * cos_w),
           amp * ((amp + 1.0_f32) + (amp - 1.0_f32) * cos_w - two_sqrt_a_alpha),
           (amp + 1.0_f32) - (amp - 1.0_f32) * cos_w + two_sqrt_a_alpha,
           2.0_f32 * ((amp - 1.0_f32) - (amp + 1.0_f32) * cos_w),
           (amp + 1.0_f32) - (amp - 1.0_f32) * cos_w - two_sqrt_a_alpha}
        when .peaking?
          {1.0_f32 + alpha * amp, -2.0_f32 * cos_w, 1.0_f32 - alpha * amp,
           1.0_f32 + alpha / amp, -2.0_f32 * cos_w, 1.0_f32 - alpha / amp}
        when .notch?
          {1.0_f32, -2.0_f32 * cos_w, 1.0_f32, 1.0_f32 + alpha, -2.0_f32 * cos_w, 1.0_f32 - alpha}
        when .allpass?
          {1.0_f32 - alpha, -2.0_f32 * cos_w, 1.0_f32 + alpha,
           1.0_f32 + alpha, -2.0_f32 * cos_w, 1.0_f32 - alpha}
        else
          {1.0_f32, 0.0_f32, 0.0_f32, 1.0_f32, 0.0_f32, 0.0_f32}
        end
      end
    end

    class BiquadState
      @x1 : Array(Float32)
      @x2 : Array(Float32)
      @y1 : Array(Float32)
      @y2 : Array(Float32)

      def initialize
        @x1 = [] of Float32
        @x2 = [] of Float32
        @y1 = [] of Float32
        @y2 = [] of Float32
      end

      def process(input : AudioBus, coeffs : BiquadCoefficients) : AudioBus
        channels = Math.max(input.channel_count, 1)
        ensure_channels(channels)

        if channels == 1
          y = process_channel(0, input.channel(0), coeffs)
          AudioBus.mono(y)
        elsif channels == 2
          y0 = process_channel(0, input.channel(0), coeffs)
          y1 = process_channel(1, input.channel(1), coeffs)
          AudioBus.stereo(y0, y1)
        else
          arr = Array(Float32).new(channels) { |channel_idx| process_channel(channel_idx, input.channel(channel_idx), coeffs) }
          AudioBus.from_channels(arr)
        end
      end

      private def process_channel(ch : Int32, x0 : Float32, coeffs : BiquadCoefficients) : Float32
        y0 = x0 * coeffs.b0 + @x1[ch] * coeffs.b1 + @x2[ch] * coeffs.b2 -
             @y1[ch] * coeffs.a1 - @y2[ch] * coeffs.a2
        @x2[ch] = @x1[ch]
        @x1[ch] = x0
        @y2[ch] = @y1[ch]
        @y1[ch] = y0
        y0
      end

      private def ensure_channels(channels : Int32) : Nil
        return if @x1.size == channels

        @x1 = resize_array(@x1, channels)
        @x2 = resize_array(@x2, channels)
        @y1 = resize_array(@y1, channels)
        @y2 = resize_array(@y2, channels)
      end

      private def resize_array(arr : Array(Float32), target : Int32) : Array(Float32)
        Array(Float32).new(target) { |i| i < arr.size ? arr[i] : 0.0_f32 }
      end
    end

    def valid_frequency_response_input?(frequency_hz : Float32, nyquist : Float32) : Bool
      frequency_hz.finite? && frequency_hz >= 0.0_f32 && frequency_hz <= nyquist
    end

    def complex_ratio_polar(
      num_re : Float32,
      num_im : Float32,
      den_re : Float32,
      den_im : Float32,
    ) : Tuple(Float32, Float32)
      den_mag_sq = den_re * den_re + den_im * den_im
      return {0.0_f32, 0.0_f32} if den_mag_sq <= Float32::EPSILON

      resp_re = (num_re * den_re + num_im * den_im) / den_mag_sq
      resp_im = (num_im * den_re - num_re * den_im) / den_mag_sq
      mag = Math.sqrt(resp_re * resp_re + resp_im * resp_im)
      phase = Math.atan2(resp_im, resp_re)
      {mag, phase}
    end

    def validate_iir_coefficients!(feedforward : Indexable(Float32), feedback : Indexable(Float32)) : Nil
      invalid = feedforward.empty? || feedforward.size > 20 ||
                feedback.empty? || feedback.size > 20 ||
                feedback[0] == 0.0_f32 ||
                feedforward.all? { |coeff| coeff == 0.0_f32 } ||
                feedforward.any? { |coeff| !coeff.finite? } ||
                feedback.any? { |coeff| !coeff.finite? } ||
                !iir_feedback_stable?(feedback)
      raise GraphError.new(GraphError::Kind::InvalidIIRFilter) if invalid
    end

    def iir_feedback_stable?(feedback : Indexable(Float32)) : Bool
      return true if feedback.size <= 1

      a0 = feedback[0].to_f64
      return false if a0.abs <= Float64::EPSILON
      return (-feedback[1].to_f64 / a0).abs < 1.0 if feedback.size == 2

      coeffs = Array(Float64).new(feedback.size) { |i| feedback[i].to_f64 / a0 }
      polynomial_roots(coeffs).all? { |root| root.magnitude < 1.0 }
    end

    def polynomial_roots(coefficients : Array(Float64)) : Array(Complex64)
      degree = coefficients.size - 1
      return [] of Complex64 if degree <= 0

      max_coeff = 0.0
      (1...coefficients.size).each do |i|
        c = coefficients[i].abs
        max_coeff = c if c > max_coeff
      end
      radius = 1.0 + max_coeff

      roots = Array(Complex64).new(degree) do |i|
        Complex64.from_polar(radius, TAU * i.to_f64 / degree.to_f64)
      end

      100.times do
        max_delta = durand_kerner_step!(coefficients, roots)
        break if max_delta < 1e-12
      end

      roots
    end

    private def durand_kerner_step!(coefficients : Array(Float64), roots : Array(Complex64)) : Float64
      max_delta = 0.0
      roots.size.times do |i|
        root = roots[i]
        denom = Complex64.new(1.0, 0.0)
        roots.size.times do |j|
          denom = denom * (root - roots[j]) if i != j
        end
        denom = Complex64.new(Float64::EPSILON, Float64::EPSILON) if denom.magnitude <= Float64::EPSILON
        delta = evaluate_polynomial(coefficients, root) / denom
        roots[i] = root - delta
        mag = delta.magnitude
        max_delta = mag if mag > max_delta
      end
      max_delta
    end

    private def evaluate_polynomial(coefficients : Array(Float64), value : Complex64) : Complex64
      acc = Complex64::ZERO
      coefficients.each do |coeff|
        acc = acc * value + Complex64.new(coeff, 0.0)
      end
      acc
    end

    def iir_frequency_response(
      feedforward : Indexable(Float32),
      feedback : Indexable(Float32),
      frequency_hz : Float32,
      sample_rate : Float32,
    ) : Tuple(Float32, Float32)
      nyquist = Math.max(sample_rate * 0.5_f32, 1.0_f32)
      unless valid_frequency_response_input?(frequency_hz, nyquist)
        return {Float32::NAN, Float32::NAN}
      end

      omega = TAU_F32 * frequency_hz / Math.max(sample_rate, 1.0_f32)
      num_re, num_im = polynomial_response(feedforward, omega)
      den_re, den_im = polynomial_response(feedback, omega)
      complex_ratio_polar(num_re, num_im, den_re, den_im)
    end

    private def polynomial_response(coefficients : Indexable(Float32), omega : Float32) : Tuple(Float32, Float32)
      re = 0.0_f32
      im = 0.0_f32
      coefficients.each_with_index do |coeff, idx|
        angle = omega * idx.to_f32
        re += coeff * Math.cos(angle)
        im -= coeff * Math.sin(angle)
      end
      {re, im}
    end

    def process_iir(
      input : AudioBus,
      feedforward : Array(Float32),
      feedback : Array(Float32),
      x_history : Array(AudioBus),
      y_history : Array(AudioBus),
    ) : AudioBus
      return input if feedforward.empty?

      channels = Math.max(input.channel_count, 1)
      x_history.unshift(input)
      x_history.pop if x_history.size > feedforward.size

      out_ch = Array(Float32).new(channels, 0.0_f32)
      x_history.each_with_index do |sample, i|
        coeff = feedforward[i]
        channels.times { |channel_idx| out_ch[channel_idx] += sample.channel(channel_idx) * coeff }
      end
      y_history.each_with_index do |sample, i|
        fb_idx = i + 1
        break if fb_idx >= feedback.size

        coeff = feedback[fb_idx]
        channels.times { |channel_idx| out_ch[channel_idx] -= sample.channel(channel_idx) * coeff }
      end

      norm = feedback.first? || 1.0_f32
      if norm.abs > Float32::EPSILON
        channels.times { |channel_idx| out_ch[channel_idx] /= norm }
      end

      output = AudioBus.from_channels(out_ch)
      y_history.unshift(output)
      max_y = Math.max(feedback.size - 1, 0)
      y_history.pop if y_history.size > max_y
      output
    end

    # Equal-power stereo panning.
    def stereo_panner_mono(value : Float32, pan : Float32) : StereoFrame
      p = pan.clamp(-1.0_f32, 1.0_f32)
      return StereoFrame.new(value, 0.0_f32) if p <= -1.0_f32
      return StereoFrame.new(0.0_f32, value) if p >= 1.0_f32

      angle = (p + 1.0_f32) * FRAC_PI_4
      StereoFrame.new(value * Math.cos(angle), value * Math.sin(angle))
    end

    def stereo_panner_frame(input : StereoFrame, pan : Float32) : StereoFrame
      p = pan.clamp(-1.0_f32, 1.0_f32)
      return StereoFrame.new(input.left + input.right, 0.0_f32) if p <= -1.0_f32
      return StereoFrame.new(0.0_f32, input.right + input.left) if p >= 1.0_f32

      if p <= 0.0_f32
        angle = (p + 1.0_f32) * FRAC_PI_2
        StereoFrame.new(input.left + input.right * Math.cos(angle), input.right * Math.sin(angle))
      else
        angle = p * FRAC_PI_2
        StereoFrame.new(input.left * Math.cos(angle), input.right + input.left * Math.sin(angle))
      end
    end

    def stereo_panner_bus(input : AudioBus, pan : Float32) : AudioBus
      if input.channel_count == 1
        AudioBus.from_frame(stereo_panner_mono(input.channel(0), pan))
      else
        AudioBus.from_frame(stereo_panner_frame(input.to_frame, pan))
      end
    end

    # WaveShaper curve lookup with optional 2x / 4x oversampling.
    def shape_sample(input : Float32, curve : Slice(Float32)) : Float32
      return input if curve.empty?
      return curve[0] if curve.size == 1

      pos = ((input.clamp(-1.0_f32, 1.0_f32) + 1.0_f32) * 0.5_f32) * (curve.size - 1).to_f32
      left = pos.floor.to_i
      right = pos.ceil.to_i
      return curve[left] if left == right

      amount = pos - left.to_f32
      curve[left] + (curve[right] - curve[left]) * amount
    end

    def oversampled_shape_sample(start_s : Float32, end_s : Float32, curve : Slice(Float32), factor : Int32) : Float32
      alpha = 1.0_f32 / factor.to_f32
      filtered = shape_sample(start_s, curve)
      factor.times do |step|
        amount = (step + 1).to_f32 / factor.to_f32
        sample = start_s + (end_s - start_s) * amount
        shaped = shape_sample(sample, curve)
        filtered += (shaped - filtered) * alpha
      end
      filtered
    end

    def process_waveshaper(
      input : AudioBus,
      curve : Slice(Float32),
      oversample : OversampleType,
      previous : AudioBus?,
    ) : AudioBus
      factor = case oversample
               when .none? then 1
               when .x2?   then 2
               when .x4?   then 4
               else             1
               end
      prev = previous || input
      ch_count = Math.max(input.channel_count, prev.channel_count)
      arr = Array(Float32).new(ch_count) do |channel_idx|
        s0 = prev.channel_or_zero(channel_idx)
        s1 = input.channel_or_zero(channel_idx)
        factor == 1 ? shape_sample(s1, curve) : oversampled_shape_sample(s0, s1, curve, factor)
      end
      AudioBus.from_channels(arr)
    end

    # Fractional delay line helpers.
    def delayed_sample(buffer : Array(AudioBus), write_index : Int32, delay_samples : Int32) : AudioBus
      len = buffer.size
      idx = (write_index + len - (delay_samples % len)) % len
      buffer[idx]
    end

    def read_fractional_delay(buffer : Array(AudioBus), write_index : Int32, delay_samples : Float64) : AudioBus
      return AudioBus.silent(1) if buffer.empty?

      if delay_samples <= Float64::EPSILON
        return buffer[(write_index + buffer.size - 1) % buffer.size]
      end

      base = delay_samples.floor.to_i
      frac = (delay_samples - base.to_f64).to_f32
      first = delayed_sample(buffer, write_index, Math.max(base, 1))
      return first if frac <= Float32::EPSILON

      second = delayed_sample(buffer, write_index, base + 1)
      first.interpolate(second, frac)
    end

    def process_delay_sample(
      buffer : Array(AudioBus),
      write_index : Int32,
      input : AudioBus,
      delay_samples : Float64,
    ) : AudioBus
      if delay_samples <= Float64::EPSILON
        buffer[write_index] = input if write_index < buffer.size
        return input
      end

      delayed = read_fractional_delay(buffer, write_index, delay_samples)
      buffer[write_index] = input if write_index < buffer.size
      delayed
    end

    # Direct time-domain convolution supporting 1, 2, and 4-channel (true stereo) IRs.
    def process_convolver(
      input : AudioBus,
      buffer : AudioBuffer,
      normalize : Bool,
      history : Array(AudioBus),
    ) : AudioBus
      impulse_len = buffer.length
      return input if impulse_len == 0

      if history.size != impulse_len
        history.clear
        impulse_len.times { history << AudioBus.silent(input.channel_count) }
      end

      impulse_channels = buffer.number_of_channels
      out_channels = if impulse_channels == 4
                       2
                     elsif input.channel_count == 1 && impulse_channels == 1
                       1
                     else
                       Math.max(input.channel_count, 2)
                     end

      history.unshift(input)
      history.pop if history.size > impulse_len

      gain = normalize ? buffer.convolver_normalization_scale : 1.0_f32
      result = Array(Float32).new(out_channels, 0.0_f32)

      history.each_with_index do |sample, idx|
        if impulse_channels == 4
          in_l = sample.channel(0)
          in_r = sample.channel(1)
          result[0] += (in_l * buffer.sample_at(0, idx) + in_r * buffer.sample_at(2, idx)) * gain
          result[1] += (in_l * buffer.sample_at(1, idx) + in_r * buffer.sample_at(3, idx)) * gain
        else
          out_channels.times do |channel_idx|
            ir_ch = channel_idx < impulse_channels ? channel_idx : 0
            result[channel_idx] += sample.channel(channel_idx) * buffer.sample_at(ir_ch, idx) * gain
          end
        end
      end

      AudioBus.from_channels(result)
    end

    # Dynamics compressor with soft knee, attack/release envelope, and 6ms lookahead.
    struct CompressorParams
      getter threshold_db : Float32
      getter knee_db : Float32
      getter ratio : Float32
      getter attack : Float32
      getter release : Float32
      getter sample_dt : Float64

      def initialize(
        @threshold_db : Float32,
        @knee_db : Float32,
        @ratio : Float32,
        @attack : Float32,
        @release : Float32,
        @sample_dt : Float64,
      )
      end
    end

    class CompressorState
      property gain_reduction_db : Float32 = 0.0_f32
      getter pre_delay : Deque(Tuple(AudioBus, Float32))

      def initialize
        @pre_delay = Deque(Tuple(AudioBus, Float32)).new
      end

      def process(input : AudioBus, params : CompressorParams) : Tuple(AudioBus, Float32)
        target_db = 0.0_f32
        input.channel_count.times do |channel_idx|
          gr = DSP.compression_gain_reduction_db(input.channel(channel_idx), params.threshold_db, params.knee_db, params.ratio)
          target_db = gr if gr < target_db
        end
        target_db = Math.min(target_db, 0.0_f32)

        tc = target_db < @gain_reduction_db ? params.attack : params.release
        alpha = DSP.smoothing_amount(tc, params.sample_dt)
        @gain_reduction_db += (target_db - @gain_reduction_db) * alpha
        gain = 10.0_f32 ** (@gain_reduction_db / 20.0_f32)
        delayed = apply_lookahead(input, gain, params.sample_dt)
        {delayed, Math.min(@gain_reduction_db, 0.0_f32)}
      end

      private def apply_lookahead(input : AudioBus, gain : Float32, sample_dt : Float64) : AudioBus
        lookahead = (0.006 / sample_dt).round.to_i
        if lookahead < 1
          @pre_delay.clear
          return input.scaled(gain)
        end

        @pre_delay.push({input, gain})
        if @pre_delay.size <= lookahead
          ch = @pre_delay.first?.try(&.[0].channel_count) || 1
          return AudioBus.silent(ch)
        end

        delayed_bus, delayed_gain = @pre_delay.shift
        delayed_bus.scaled(delayed_gain)
      end
    end

    def compression_gain_reduction_db(
      input : Float32,
      threshold_db : Float32,
      knee_db : Float32,
      ratio : Float32,
    ) : Float32
      mag = input.abs.to_f32
      return 0.0_f32 if mag <= Float32::EPSILON

      input_db = 20.0_f32 * Math.log10(mag)
      r = Math.max(ratio, 1.0_f32)
      knee = Math.max(knee_db, 0.0_f32)
      over_db = input_db - threshold_db

      gain_db = if knee > 0.0_f32 && over_db > -0.5_f32 * knee && over_db < 0.5_f32 * knee
                  kp = over_db + 0.5_f32 * knee
                  (1.0_f32 / r - 1.0_f32) * kp * kp / (2.0_f32 * knee)
                elsif over_db > 0.0_f32
                  over_db * (1.0_f32 / r - 1.0_f32)
                else
                  0.0_f32
                end
      Math.min(gain_db, 0.0_f32)
    end

    def smoothing_amount(time_constant : Float32, sample_dt : Float64) : Float32
      return 1.0_f32 if !time_constant.finite? || time_constant <= Float32::EPSILON

      (1.0 - Math.exp(-sample_dt / time_constant.to_f64)).to_f32
    end

    # 3D Spatial Panner math.
    struct Vec3
      getter x : Float32
      getter y : Float32
      getter z : Float32

      def initialize(@x : Float32, @y : Float32, @z : Float32)
      end

      def dot(other : self) : Float32
        @x * other.x + @y * other.y + @z * other.z
      end

      def cross(other : self) : self
        Vec3.new(
          @y * other.z - @z * other.y,
          @z * other.x - @x * other.z,
          @x * other.y - @y * other.x
        )
      end

      def length : Float32
        Math.sqrt(@x * @x + @y * @y + @z * @z)
      end

      def normalize? : Vec3?
        len = length
        return if !len.finite? || len <= Float32::EPSILON

        Vec3.new(@x / len, @y / len, @z / len)
      end
    end

    struct PannerSpatialParams
      getter position : Vec3
      getter orientation : Vec3
      getter distance_model : DistanceModel
      getter ref_distance : Float32
      getter max_distance : Float32
      getter rolloff_factor : Float32
      getter cone_inner_angle : Float32
      getter cone_outer_angle : Float32
      getter cone_outer_gain : Float32

      def initialize(
        @position : Vec3,
        @orientation : Vec3,
        @distance_model : DistanceModel,
        @ref_distance : Float32,
        @max_distance : Float32,
        @rolloff_factor : Float32,
        @cone_inner_angle : Float32,
        @cone_outer_angle : Float32,
        @cone_outer_gain : Float32,
      )
      end
    end

    def listener_relative_coordinates(vector : Vec3, listener_forward : Vec3, listener_up : Vec3) : Vec3
      forward = listener_forward.normalize? || Vec3.new(0.0_f32, 0.0_f32, -1.0_f32)
      up = listener_up.normalize? || Vec3.new(0.0_f32, 1.0_f32, 0.0_f32)
      right = forward.cross(up).normalize? || Vec3.new(1.0_f32, 0.0_f32, 0.0_f32)
      ortho_up = right.cross(forward).normalize? || up
      Vec3.new(vector.dot(right), vector.dot(ortho_up), vector.dot(forward))
    end

    def pan_position(input : AudioBus, params : PannerSpatialParams) : AudioBus
      distance = params.position.length
      ref_dist = Math.max(params.ref_distance, Float32::MIN_POSITIVE)
      max_dist = Math.max(params.max_distance, ref_dist)
      clamped_dist = Math.max(distance, ref_dist)

      attenuation = case params.distance_model
                    when .linear?
                      span = Math.max(max_dist - ref_dist, Float32::MIN_POSITIVE)
                      (1.0_f32 - params.rolloff_factor * (clamped_dist - ref_dist) / span).clamp(0.0_f32, 1.0_f32)
                    when .inverse?
                      ref_dist / (ref_dist + params.rolloff_factor * (clamped_dist - ref_dist))
                    when .exponential?
                      (clamped_dist / ref_dist) ** (-params.rolloff_factor)
                    else
                      1.0_f32
                    end

      cg = cone_gain(params)
      x = params.position.x
      pan = x.abs <= Float32::EPSILON ? 0.0_f32 : (x / (1.0_f32 + x.abs.to_f32)).clamp(-1.0_f32, 1.0_f32)
      stereo_panner_bus(input.scaled(attenuation * cg), pan)
    end

    def cone_gain(params : PannerSpatialParams) : Float32
      return 1.0_f32 if params.cone_inner_angle >= 360.0_f32 && params.cone_outer_angle >= 360.0_f32

      src_len = params.position.length
      ori_len = params.orientation.length
      return 1.0_f32 if src_len <= Float32::EPSILON || ori_len <= Float32::EPSILON

      dot = -params.position.dot(params.orientation) / (src_len * ori_len)
      angle = (Math.acos(dot.clamp(-1.0_f32, 1.0_f32)) * 180.0_f32 / Math::PI.to_f32)
      inner = Math.min(params.cone_inner_angle, params.cone_outer_angle) * 0.5_f32
      outer = Math.max(params.cone_outer_angle, params.cone_inner_angle) * 0.5_f32

      if angle <= inner
        1.0_f32
      elsif angle >= outer || (outer - inner).abs <= Float32::EPSILON
        params.cone_outer_gain
      else
        amount = (angle - inner) / (outer - inner)
        1.0_f32 + (params.cone_outer_gain - 1.0_f32) * amount
      end
    end

    # Analyser ring buffer and Blackman-windowed FFT spectrum analyzer.
    class AnalyserState
      property min_decibels : Float32
      property max_decibels : Float32
      property smoothing_time_constant : Float32
      property? frequency_dirty : Bool
      @buffer : Slice(Float32)
      @previous_frequency : Slice(Float32)
      @frequency_data : Slice(Float32)
      @cursor : Int32
      @filled : Bool

      def initialize(size : Int32 = 2048)
        n = Math.max(size, 32)
        @buffer = Slice(Float32).new(n, 0.0_f32)
        @previous_frequency = Slice(Float32).new(n // 2, 0.0_f32)
        @frequency_data = Slice(Float32).new(n // 2, -Float32::INFINITY)
        @frequency_dirty = true
        @cursor = 0
        @filled = false
        @min_decibels = -100.0_f32
        @max_decibels = -30.0_f32
        @smoothing_time_constant = 0.8_f32
      end

      def fft_size : Int32
        @buffer.size
      end

      def frequency_bin_count : Int32
        @buffer.size // 2
      end

      def resize(size : Int32) : Nil
        n = Math.max(size, 32)
        @buffer = Slice(Float32).new(n, 0.0_f32)
        @previous_frequency = Slice(Float32).new(n // 2, 0.0_f32)
        @frequency_data = Slice(Float32).new(n // 2, -Float32::INFINITY)
        @frequency_dirty = true
        @cursor = 0
        @filled = false
      end

      def push_bus(bus : AudioBus) : Nil
        push_sample(bus.downmix_mono)
      end

      def push_sample(sample : Float32) : Nil
        @buffer[@cursor] = sample
        @frequency_dirty = true
        @cursor = (@cursor + 1) % @buffer.size
        @filled = true if @cursor == 0
      end

      def time_domain_data : Array(Float32)
        n = @buffer.size
        if @filled
          Array(Float32).new(n) { |i| @buffer[(@cursor + i) % n] }
        else
          Array(Float32).new(n) { |i| @buffer[i] }
        end
      end

      def observed_samples : Array(Float32)
        if @filled
          time_domain_data
        else
          Array(Float32).new(@cursor) { |i| @buffer[i] }
        end
      end

      def peak : Float32
        max_val = 0.0_f32
        observed_samples.each do |sample|
          a = sample.abs.to_f32
          max_val = a if a > max_val
        end
        max_val
      end

      def rms : Float32
        samples = observed_samples
        return 0.0_f32 if samples.empty?

        sum = 0.0_f64
        samples.each { |sample| sum += sample.to_f64 * sample.to_f64 }
        Math.sqrt(sum / samples.size.to_f64).to_f32
      end

      def frequency_data : Array(Float32)
        recompute_frequency! if @frequency_dirty
        Array(Float32).new(@frequency_data.size) { |i| @frequency_data[i] }
      end

      private def recompute_frequency! : Nil
        size = @buffer.size
        bins = size // 2
        data = time_domain_data
        re = Slice(Float64).new(size, 0.0)
        im = Slice(Float64).new(size, 0.0)
        size.times do |i|
          re[i] = data[i].to_f64 * DSP.blackman_window(i, size).to_f64
        end
        DSP.fft!(re, im, inverse: false)

        smoothing = @smoothing_time_constant
        inv_size = 1.0_f64 / size.to_f64
        bins.times do |bin|
          mag = (Math.hypot(re[bin], im[bin]) * inv_size).to_f32
          smoothed = @previous_frequency[bin] * smoothing + mag * (1.0_f32 - smoothing)
          @previous_frequency[bin] = smoothed
          @frequency_data[bin] = 20.0_f32 * Math.log10(Math.max(smoothed, 1.0e-12_f32))
        end
        @frequency_dirty = false
      end
    end

    def blackman_window(index : Int32, size : Int32) : Float32
      return 0.0_f32 if size <= 0

      phase = TAU_F32 * index.to_f32 / size.to_f32
      0.42_f32 - 0.5_f32 * Math.cos(phase) + 0.08_f32 * Math.cos(2.0_f32 * phase)
    end

    def sample_to_byte(sample : Float32) : UInt8
      (128.0_f32 * (1.0_f32 + sample.clamp(-1.0_f32, 1.0_f32))).floor.clamp(0.0_f32, 255.0_f32).to_u8
    end

    def decibels_to_byte(decibels : Float32, min_db : Float32, max_db : Float32) : UInt8
      return 0_u8 if max_db <= min_db

      (((decibels - min_db) / (max_db - min_db)).clamp(0.0_f32, 1.0_f32) * 255.0_f32).floor.to_u8
    end

    # Timing and buffer-loop helpers.
    def k_rate_quantum_start(time : Float64, sample_dt : Float64) : Float64
      return time unless sample_dt.finite? && sample_dt > 0.0

      q_dur = sample_dt * RENDER_QUANTUM_SIZE.to_f64
      (time / q_dur).floor * q_dur
    end

    def frame_index_for_time(time : Float64, quantum_start : Float64, sample_dt : Float64, frames : Int32) : Int32
      return frames unless time.finite? && sample_dt.finite? && sample_dt > 0.0

      Math.max(((time - quantum_start) / sample_dt).ceil.to_i, 0)
    end

    def effective_loop_range(loop_range : Tuple(Float64, Float64)?, buffer_duration : Float64) : Tuple(Float64, Float64)
      raw_start, raw_end = loop_range || {0.0, 0.0}
      ls = Math.min(Math.max(raw_start, 0.0), buffer_duration)
      le = raw_end > 0.0 ? Math.min(raw_end, buffer_duration) : buffer_duration
      le > ls ? {ls, le} : {0.0, buffer_duration}
    end

    def wrap_loop_source_time(
      source_time : Float64,
      loop_start : Float64,
      loop_end : Float64,
      playback_rate : Float32,
    ) : Float64
      loop_dur = loop_end - loop_start
      return source_time if loop_dur <= Float64::EPSILON

      if source_time >= loop_end || (playback_rate < 0.0_f32 && source_time < loop_start)
        delta = source_time - loop_start
        rem = delta - (delta / loop_dur).floor * loop_dur
        loop_start + rem
      else
        source_time
      end
    end

    def buffer_source_duration_elapsed?(source_time : Float64, offset : Float64, duration : Float64?) : Bool
      return false unless dur = duration

      source_time >= offset ? (source_time >= offset + dur) : (source_time <= offset - dur)
    end

    def buffer_source_out_of_bounds?(source_time : Float64, buffer_duration : Float64) : Bool
      source_time < 0.0 || source_time >= buffer_duration
    end
  end
end

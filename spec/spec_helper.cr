require "spec"
require "../src/melody-bay"

def rms_of(samples : Indexable(Float32)) : Float32
  return 0.0_f32 if samples.empty?

  sum = 0.0_f64
  samples.each { |sample| sum += sample.to_f64 * sample.to_f64 }
  Math.sqrt(sum / samples.size.to_f64).to_f32
end

def mean_of(samples : Indexable(Float32)) : Float32
  return 0.0_f32 if samples.empty?

  sum = 0.0_f64
  samples.each { |sample| sum += sample.to_f64 }
  (sum / samples.size.to_f64).to_f32
end

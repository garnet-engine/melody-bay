module MelodyBay
  # Parser and validator for sequencer parameter automation targets like
  # `"gain"`, `"output.gain"`, `"gain#1"`, or `"source.playbackRate"`.
  module AutomationTargets
    extend self

    struct ParsedTarget
      getter label : String?
      getter param_name : String
      getter index : Int32?

      def initialize(@label : String?, @param_name : String, @index : Int32?)
      end

      def matches_label?(node_label : String?) : Bool
        @label.nil? || node_label == @label
      end
    end

    KNOWN_PARAMS = Set{
      "gain",
      "frequency",
      "detune",
      "offset",
      "playbackRate",
      "playback_rate",
      "pan",
      "delayTime",
      "delay_time",
      "q",
      "Q",
      "filterGain",
      "filter_gain",
      "threshold",
      "knee",
      "ratio",
      "attack",
      "release",
    }

    def parse(target : String) : ParsedTarget?
      raw = target
      index : Int32? = nil

      if hash_pos = raw.rindex('#')
        name_part = raw[0...hash_pos]
        idx_part = raw[(hash_pos + 1)..]
        return if name_part.empty?

        parsed_idx = idx_part.to_i?
        return if parsed_idx.nil? || parsed_idx < 0

        raw = name_part
        index = parsed_idx
      end

      label : String? = nil
      param_name = raw

      if dot_pos = raw.index('.')
        lbl = raw[0...dot_pos]
        pname = raw[(dot_pos + 1)..]
        return if lbl.empty? || pname.empty?

        label = lbl
        param_name = pname
      end

      return unless KNOWN_PARAMS.includes?(param_name)

      ParsedTarget.new(label, param_name, index)
    end

    def validate_shape!(track_id : TrackId, automation : TimedAutomationEvent) : Nil
      case automation.shape
      when .set_value?, .linear_ramp?
        unless automation.value.finite?
          raise SequencerValidationError.new(
            SequencerValidationError::Kind::InvalidAutomationValue,
            track_id,
            automation.target,
            "invalid automation value #{automation.value} for target '#{automation.target}' on track '#{track_id.name}'"
          )
        end
      when .value_curve?
        if !automation.duration_seconds.finite? || automation.duration_seconds <= 0.0
          raise SequencerValidationError.new(
            SequencerValidationError::Kind::InvalidAutomationDuration,
            track_id,
            automation.target,
            "invalid automation duration #{automation.duration_seconds} for target '#{automation.target}' on track '#{track_id.name}'"
          )
        end
        vals = automation.curve_values
        if vals.nil? || vals.any? { |v| !v.finite? }
          raise SequencerValidationError.new(
            SequencerValidationError::Kind::InvalidAutomationValue,
            track_id,
            automation.target,
            "invalid automation curve values for target '#{automation.target}' on track '#{track_id.name}'"
          )
        end
      end
    end
  end
end

# frozen_string_literal: true

# Loaded with RUBYOPT=-r<this file> in the jump pod (REPORT.md "Wave 23 ... start order"). openstudio-analysis
# ServerApi#run posts the lhs start and the batch_run start back to back; with more than one analysis_wrappers worker
# the batch_run start can finish before lhs has made the data points, and the analysis completes with all points na.
# This patch makes the batch_run start wait until the analysis has data points and their count is stable.
module SerialBatchRunStart
  TIMEOUT_S = Integer(ENV.fetch('SERIAL_START_TIMEOUT', '1800'))
  POLL_S = Float(ENV.fetch('SERIAL_START_POLL', '10'))

  def start_analysis(analysis_id, options)
    wait_for_data_points(analysis_id) if options[:analysis_type].to_s.start_with?('batch_run')
    super
  end

  def data_point_count(analysis_id)
    (get_datapoint_status(analysis_id) || []).size
  rescue StandardError
    0
  end

  # Wait until the count is > 0 and the same on two polls in a row; proceed after TIMEOUT_S anyway (logged).
  def wait_for_data_points(analysis_id, timeout: TIMEOUT_S, poll: POLL_S)
    t0 = Time.now
    last = -1
    loop do
      n = data_point_count(analysis_id)
      if n.positive? && n == last
        puts "SerialBatchRunStart: #{n} data points after #{(Time.now - t0).round} s; starting batch_run"
        return n
      end
      if Time.now - t0 > timeout
        puts "SerialBatchRunStart: WARNING timeout after #{timeout} s with #{n} data points; starting batch_run"
        return n
      end
      last = n
      sleep poll
    end
  end
end

# Prepend when ServerApi is defined (openstudio_meta sets GEM_HOME itself, so it cannot be required here).
if defined?(OpenStudio::Analysis::ServerApi)
  OpenStudio::Analysis::ServerApi.prepend(SerialBatchRunStart)
else
  SerialBatchRunStartHook = TracePoint.new(:end) do |tp|
    # Module#name directly: some modules (REXML::Functions) define their own `name`
    if tp.self.is_a?(Module) && Module.instance_method(:name).bind_call(tp.self) == 'OpenStudio::Analysis::ServerApi'
      tp.self.prepend(SerialBatchRunStart)
      SerialBatchRunStartHook.disable
    end
  end
  SerialBatchRunStartHook.enable
end

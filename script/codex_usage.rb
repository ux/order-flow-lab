#!/usr/bin/env ruby

require 'json'
require 'set'

abort "Usage: ruby #{__FILE__} FILE.jsonl [FILE.jsonl ...]" if ARGV.empty?

seen_responses = Set.new
totals = Hash.new { |groups, key| groups[key] = Hash.new(0) }

ARGF.each_line do |line|
  next if line.strip.empty?

  event = JSON.parse(line)
  next unless event['type'] == 'token_usage_record'

  record = event.fetch('payload')
  next unless seen_responses.add?(record.fetch('response_id'))

  usage = record.fetch('usage')
  group = totals[record.values_at('root_turn_id', 'thread_id')]
  group[:requests] += 1
  group[:input] += usage.fetch('input_tokens')
  group[:cached] += usage.fetch('cached_input_tokens')
  group[:output] += usage.fetch('output_tokens')
end

puts %w[root_turn_id thread_id model_requests input_tokens cached_input_tokens
        uncached_input_tokens output_tokens cache_hit_ratio].join("\t")

totals.each do |(root_turn_id, thread_id), group|
  requests, input, cached, output = group.values_at(:requests, :input, :cached, :output)
  hit_ratio = input.zero? ? 0.0 : cached.fdiv(input)
  puts [root_turn_id, thread_id, requests, input, cached, input - cached, output,
        format('%.2f%%', hit_ratio * 100)].join("\t")
end

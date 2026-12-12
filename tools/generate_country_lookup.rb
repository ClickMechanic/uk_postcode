require 'csv'
require 'uk_postcode/tree'

COUNTRIES = {
  'E92000001' => :england,
  'N92000002' => :northern_ireland,
  'S92000003' => :scotland,
  'W92000004' => :wales,
  'L93000001' => :channel_islands,
  'M83000003' => :isle_of_man
}

tree = UKPostcode::Tree.new.tap { | t|
  CSV.new(ARGF, headers: [:postcode, :country]).each do |row|
    path = row[:postcode].scan(/\S/)
    unless path.any? && path.all? { |ch| ch.match?(/\A[A-Za-z0-9]\z/) }
      abort "Refusing postcode with unexpected characters: #{row[:postcode].inspect}"
    end
    t.insert path, COUNTRIES.fetch(row[:country])
  end
}.compress

puts <<END
module UKPostcode
  COUNTRY_LOOKUP = {
END
(COUNTRIES.values - [:northern_ireland]).each do |country|
  regexp = tree.filter(country).regexp
  # A regexp literal would evaluate #{...} when the file loads; a dumped
  # string passed to Regexp.new cannot.
  puts "    #{country}: Regexp.new(#{regexp.source.dump}),"
end
puts <<END
    northern_ireland: /^BT/
  }
end
END

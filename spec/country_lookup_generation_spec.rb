require "fileutils"
require "open3"
require "tmpdir"

describe "generated country lookup" do
  let(:root) { File.expand_path("..", __dir__) }

  # Postcode text from the downloaded archive is written into Ruby source and
  # then loaded with the gem. A record must not be able to run a command on
  # either step. Refusing the input without running anything is safe; emitting
  # a lookup that loads and does not run the command is safe too.
  it "does not execute commands carried in postcode data when the gem loads the lookup" do
    Dir.mktmpdir("country-lookup") do |dir|
      marker_name = "lookup-exec-marker"
      marker_path = File.join(dir, marker_name)
      # Built without interpolation so this spec does not run the command itself.
      payload = "#" + "{`" + "touch${IFS}" + marker_name + "`}"

      wide = File.join(dir, "onspd.csv")
      rows = [
        [payload + "A", "E92000001"],
        [payload + "B", "W92000004"],
        ["EH1 1AA", "S92000003"],
        ["GY1 1AA", "L93000001"],
        ["IM1 1AA", "M83000003"]
      ]
      File.write(wide, rows.map { |postcode, country|
        fields = Array.new(15, "")
        fields[0] = postcode
        fields[14] = country
        fields.join(",")
      }.join("\n") + "\n")

      filtered = File.join(dir, "postcodes.csv")
      _cut_out, cut_err, cut_status = Open3.capture3(
        "bash", "-c",
        'cut -d, -f 1,15 "$1" | grep "[A-Z]" | grep -v NPT > "$2"',
        "bash", wide, filtered
      )
      expect(cut_status).to be_success, cut_err

      stdout, _stderr, gen_status = Open3.capture3(
        "ruby", "-I#{File.join(root, "lib")}",
        File.join(root, "tools/generate_country_lookup.rb"),
        filtered,
        chdir: root
      )

      if gen_status.success?
        overlay = File.join(dir, "overlay")
        FileUtils.mkdir_p(File.join(overlay, "uk_postcode"))
        File.write(File.join(overlay, "uk_postcode", "country_lookup.rb"), stdout)

        loader = File.join(dir, "load_lookup.rb")
        File.write(loader, <<~RUBY)
          $LOAD_PATH.unshift(#{File.join(root, "lib").inspect})
          $LOAD_PATH.unshift(#{overlay.inspect})
          require "uk_postcode"
        RUBY
        _load_out, load_err, load_status = Open3.capture3("ruby", loader, chdir: dir)
        expect(load_status).to be_success, load_err
      end

      expect(File.exist?(marker_path)).to eq(false)
    end
  end
end

defmodule Phoenix.DigesterTest do
  use ExUnit.Case, async: true

  @output_path Path.join("tmp", "phoenix_digest")
  @fake_now 32_132_173
  @hash_regex ~S"[a-fA-F\d]{32}"

  defmodule DigestTestCompressor do
    @behaviour Phoenix.Digester.Compressor
    def compress_file(_file_path, _content), do: :error
    def file_extensions, do: [".digest_test"]
  end

  setup do
    File.rm_rf!(@output_path)
    on_exit(fn -> File.rm_rf!(@output_path) end)

    # Some environments set it, such as a Nix shell, and the
    # tests expect the current time in the cache manifest
    System.delete_env("SOURCE_DATE_EPOCH")
    :ok
  end

  describe "compile" do
    test "fails when the given paths are invalid" do
      assert {:error, :invalid_path} = Phoenix.Digester.compile("nonexistent path", "/ ?? /path", true)
    end

    test "digests and compress files" do
      input_path = "test/fixtures/digest/priv/static/"
      assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)
      output_files = assets_files(@output_path)

      assert "phoenix.png" in output_files
      refute "phoenix.png.gz" in output_files
      assert "app.js" in output_files
      assert "app.js.gz" in output_files
      assert "app.js.map" in output_files
      assert "app.js.map.gz" in output_files
      assert "css/app.css" in output_files
      assert "css/app.css.gz" in output_files
      assert "manifest.json" in output_files
      assert "manifest.json.gz" in output_files
      assert "cache_manifest.json" in output_files
      assert Enum.any?(output_files, &String.match?(&1, ~r/(phoenix-#{@hash_regex}\.png)/))
      refute Enum.any?(output_files, &String.match?(&1, ~r/(phoenix-#{@hash_regex}\.png\.gz)/))

      json = Path.join(@output_path, "cache_manifest.json") |> json_read!()
      assert json["latest"]["phoenix.png"] =~ ~r"phoenix-#{@hash_regex}.png"
      assert json["version"] == 1
    end

    test "includes existing digests in new cache manifest" do
      source_path = "test/fixtures/digest/priv/static/"
      input_path = "tmp/digest/static"

      File.rm_rf!(input_path)
      :ok = File.mkdir_p!(@output_path)
      :ok = File.mkdir_p!(input_path)

      {:ok, _} = File.cp_r(source_path, input_path)

      :ok =
        File.cp(
          Path.join(source_path, "foo.css"),
          Path.join(@output_path, "foo-d978852bea6530fcd197b5445ed008fd.css")
        )

      :ok =
        File.cp(
          "test/fixtures/digest/compile/cache_manifest.json",
          Path.join(@output_path, "cache_manifest.json")
        )

      assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)

      json = Path.join(@output_path, "cache_manifest.json") |> json_read!()

      # Keep old entries
      assert json["digests"]["foo-d978852bea6530fcd197b5445ed008fd.css"]["logical_path"] ==
               "foo.css"

      # Update mtime
      assert_in_delta json["digests"]["foo-d978852bea6530fcd197b5445ed008fd.css"]["mtime"],
                      now(),
                      2

      # Add new entries
      key = Enum.find(Map.keys(json["digests"]), &(&1 =~ ~r"phoenix-#{@hash_regex}.png"))
      assert json["version"] == 1
      assert is_integer(json["digests"][key]["mtime"])
      assert json["digests"][key]["logical_path"] == "phoenix.png"
      assert json["digests"][key]["size"] == 13900
      assert json["digests"][key]["digest"] =~ ~r"#{@hash_regex}"

      assert json["digests"][key]["sha512"] ==
               "93pY5dBa8nHHi0Zfj75O/vXCBXb+UvEVCyU7Yd3pzOJ7o1wkYBWbvs3pVXhBChEmo8MDANT11vsggo2+bnYqoQ=="
    after
      File.rm_rf!("tmp/digest")
    end

    test "excludes compiled files" do
      input_path = "test/fixtures/digest/priv/static/"
      assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)
      output_files = assets_files(@output_path)

      json = Path.join(@output_path, "cache_manifest.json") |> json_read!()
      refute json["latest"]["precompressed.js.gz"]

      assert :ok = Phoenix.Digester.compile(@output_path, @output_path, true)
      assert output_files == assets_files(@output_path)
    end

    test "old versions maintain their mtime" do
      source_path = "test/fixtures/digest/priv/static/"
      input_path = "tmp/digest/static"
      File.rm_rf!(input_path)
      :ok = File.mkdir_p!(@output_path)
      :ok = File.mkdir_p!(input_path)

      :ok =
        File.cp(
          Path.join(source_path, "foo.css"),
          Path.join(@output_path, "foo-d978852bea6530fcd197b5445ed008fd.css")
        )

      :ok =
        File.cp(
          "test/fixtures/digest/compile/cache_manifest.json",
          Path.join(@output_path, "cache_manifest.json")
        )

      File.write!(Path.join(input_path, "foo.css"), ".foo { background-color: blue }")

      assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)
      json = Path.join(@output_path, "cache_manifest.json") |> json_read!()

      assert json["digests"]["foo-d978852bea6530fcd197b5445ed008fd.css"]["mtime"] == 32_132_171

      assert_in_delta json["digests"]["foo-1198fd3c7ecf0e8f4a33a6e4fc5ae168.css"]["mtime"],
                      now(),
                      2
    after
      File.rm_rf!("tmp/digest")
    end

    test "uses SOURCE_DATE_EPOCH as the mtime of new versions" do
      put_source_date_epoch("1700000000")

      input_path = "test/fixtures/digest/priv/static/"
      assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)
      json = Path.join(@output_path, "cache_manifest.json") |> json_read!()

      mtimes = for {_, digest} <- json["digests"], uniq: true, do: digest["mtime"]
      assert mtimes == [:calendar.datetime_to_gregorian_seconds({{2023, 11, 14}, {22, 13, 20}})]
    end

    test "uses the current time when SOURCE_DATE_EPOCH is not a Unix timestamp" do
      put_source_date_epoch("2023-11-14")

      input_path = "test/fixtures/digest/priv/static/"
      assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)
      json = Path.join(@output_path, "cache_manifest.json") |> json_read!()

      for {_, digest} <- json["digests"] do
        assert_in_delta digest["mtime"], now(), 2
      end
    end

    test "writes the keys of each digest in sorted order" do
      input_path = "test/fixtures/digest/priv/static/"
      assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)
      manifest = File.read!(Path.join(@output_path, "cache_manifest.json"))

      keys =
        ~r/"(digest|logical_path|mtime|sha512|size)":/
        |> Regex.scan(manifest, capture: :all_but_first)
        |> List.flatten()

      assert keys |> Enum.chunk_every(5) |> Enum.uniq() ==
               [~w(digest logical_path mtime sha512 size)]
    end

    test "excludes files that no longer exist from cache manifest" do
      input_path = "tmp/digest/static"
      File.rm_rf!(input_path)
      :ok = File.mkdir_p!(input_path)

      :ok =
        File.cp(
          "test/fixtures/digest/compile/cache_manifest.json",
          Path.join(input_path, "cache_manifest.json")
        )

      assert :ok = Phoenix.Digester.compile(input_path, input_path, true)

      json = Path.join(input_path, "cache_manifest.json") |> json_read!()
      assert json["digests"] == %{}
    after
      File.rm_rf!("tmp/digest")
    end

    test "digests and compress nested files" do
      input_path = "test/fixtures/digest/priv/"
      assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)

      output_files = assets_files(@output_path)

      assert "static/phoenix.png" in output_files
      refute "static/phoenix.png.gz" in output_files
      assert "cache_manifest.json" in output_files
      assert Enum.any?(output_files, &String.match?(&1, ~r/(phoenix-#{@hash_regex}\.png)/))
      refute Enum.any?(output_files, &String.match?(&1, ~r/(phoenix-#{@hash_regex}\.png\.gz)/))

      json = Path.join(@output_path, "cache_manifest.json") |> json_read!()
      assert json["latest"]["static/phoenix.png"] =~ ~r"static/phoenix-#{@hash_regex}\.png"
    end

    test "keeps old version in cache manifest when digesting twice" do
      input_path = Path.join("tmp", "phoenix_digest_twice")
      input_file = Path.join(input_path, "file.js")

      try do
        File.rm_rf!(input_path)
        File.mkdir_p!(input_path)
        File.mkdir_p!(@output_path)

        File.write!(input_file, "console.log('test');")
        assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)

        json1 = Path.join(@output_path, "cache_manifest.json") |> json_read!()
        assert Enum.count(json1["digests"]) == 1

        File.write!(input_file, "console.log('test2');")
        assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)

        json2 = Path.join(@output_path, "cache_manifest.json") |> json_read!()
        assert Enum.count(json2["digests"]) == 2
      after
        File.rm_rf!(input_path)
      end
    end

    test "doesn't duplicate files when digesting and compressing twice" do
      input_path = Path.join("tmp", "phoenix_digest_twice")
      input_file = Path.join(input_path, "file.js")

      try do
        File.rm_rf!(input_path)
        File.mkdir_p!(input_path)
        File.write!(input_file, "console.log('test');")

        assert :ok = Phoenix.Digester.compile(input_path, input_path, true)
        assert :ok = Phoenix.Digester.compile(input_path, input_path, true)

        output_files = assets_files(input_path)
        refute "file.js.gz.gz" in output_files
        refute "cache_manifest.json.gz" in output_files
        refute Enum.any?(output_files, &(&1 =~ ~r/file-#{@hash_regex}.[\w|\d]*.[-#{@hash_regex}/))
      after
        File.rm_rf!(input_path)
      end
    end

    test "digests only absolute and relative asset paths found within stylesheets with vsn" do
      input_path = "test/fixtures/digest/priv/static/"
      assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)

      digested_css_filename =
        assets_files(@output_path)
        |> Enum.find(&(&1 =~ ~r"app-#{@hash_regex}.css"))

      digested_css =
        Path.join(@output_path, digested_css_filename)
        |> File.read!()

      refute digested_css =~ ~r"/phoenix\.png"
      refute digested_css =~ ~r"\.\./images/relative\.png"
      assert digested_css =~ ~r"/phoenix-#{@hash_regex}\.png\?vsn=d"
      assert digested_css =~ ~r"\.\./images/relative-#{@hash_regex}\.png\?vsn=d"

      refute digested_css =~ ~r"http://www.phoenixframework.org/absolute-#{@hash_regex}.png"
      assert digested_css =~ ~r"http://www.phoenixframework.org/absolute.png"
    end

    test "digests only absolute and relative asset paths found within stylesheets without vsn" do
      input_path = "test/fixtures/digest/priv/static/"
      assert :ok = Phoenix.Digester.compile(input_path, @output_path, false)

      digested_css_filename =
        assets_files(@output_path)
        |> Enum.find(&(&1 =~ ~r"app-#{@hash_regex}.css"))

      digested_css =
        Path.join(@output_path, digested_css_filename)
        |> File.read!()

      refute digested_css =~ ~r"/phoenix\.png"
      refute digested_css =~ ~r"\.\./images/relative\.png"
      assert digested_css =~ ~r"/phoenix-#{@hash_regex}\.png"
      assert digested_css =~ ~r"\.\./images/relative-#{@hash_regex}\.png"

      refute digested_css =~ ~r"http://www.phoenixframework.org/absolute-#{@hash_regex}.png"
      assert digested_css =~ ~r"http://www.phoenixframework.org/absolute.png"
    end

    test "keeps the query string and fragment of stylesheet asset references" do
      input_path = Path.join("tmp", "phoenix_digest_query_fragment")

      try do
        File.rm_rf!(input_path)
        File.mkdir_p!(Path.join(input_path, "css"))
        File.mkdir_p!(Path.join(input_path, "fonts"))
        File.mkdir_p!(Path.join(input_path, "images"))
        File.write!(Path.join(input_path, "fonts/inter.woff2"), "font")
        File.write!(Path.join(input_path, "fonts/icons.eot"), "eot")
        File.write!(Path.join(input_path, "images/icons.svg"), "<svg></svg>")
        File.write!(Path.join(input_path, "images/logo.png"), "png")

        File.write!(Path.join(input_path, "css/app.css"), """
        @font-face { src: url("../fonts/inter.woff2?v=4.0") format("woff2"); }
        @font-face { src: url('../fonts/icons.eot?#iefix&v=4.7.0') format('embedded-opentype'); }
        .icon { background-image: url(../images/icons.svg#home); }
        .logo { background-image: url('/images/logo.png?v=1#top'); }
        .gradient { fill: url(#gradient); }
        """)

        read_digested_css = fn ->
          digested_css_filename =
            assets_files(@output_path)
            |> Enum.find(&(&1 =~ ~r"app-#{@hash_regex}.css"))

          @output_path |> Path.join(digested_css_filename) |> File.read!()
        end

        assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)
        digested_css = read_digested_css.()

        assert digested_css =~ ~r"url\(\"\.\./fonts/inter-#{@hash_regex}\.woff2\?vsn=d&v=4\.0\"\)"

        assert digested_css =~
                 ~r"url\('\.\./fonts/icons-#{@hash_regex}\.eot\?vsn=d#iefix&v=4\.7\.0'\)"

        assert digested_css =~ ~r"url\(\.\./images/icons-#{@hash_regex}\.svg\?vsn=d#home\)"
        assert digested_css =~ ~r"url\('/images/logo-#{@hash_regex}\.png\?vsn=d&v=1#top'\)"
        assert digested_css =~ "url(#gradient)"

        File.rm_rf!(@output_path)
        assert :ok = Phoenix.Digester.compile(input_path, @output_path, false)
        digested_css = read_digested_css.()

        assert digested_css =~ ~r"url\(\"\.\./fonts/inter-#{@hash_regex}\.woff2\?v=4\.0\"\)"
        assert digested_css =~ ~r"url\('\.\./fonts/icons-#{@hash_regex}\.eot\?#iefix&v=4\.7\.0'\)"
        assert digested_css =~ ~r"url\(\.\./images/icons-#{@hash_regex}\.svg#home\)"
        assert digested_css =~ ~r"url\('/images/logo-#{@hash_regex}\.png\?v=1#top'\)"
        assert digested_css =~ "url(#gradient)"
      after
        File.rm_rf!(input_path)
      end
    end

    test "sha512 matches content of digested file" do
      input_path = "test/fixtures/digest/priv/static/"
      assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)

      digested_css_filename =
        assets_files(@output_path)
        |> Enum.find(&(&1 =~ ~r"app-#{@hash_regex}.css"))

      digested_css =
        Path.join(@output_path, digested_css_filename)
        |> File.read!()

      cache_manifest_file =
        @output_path
        |> assets_files()
        |> Enum.find(&(&1 =~ ~r"cache_manifest.json"))

      json = Path.join(@output_path, cache_manifest_file) |> json_read!()
      integrity = Base.encode64(:crypto.hash(:sha512, digested_css))
      assert json["digests"][digested_css_filename]["sha512"] == integrity
    end

    test "digests sourceMappingURL asset paths found within javascript source files" do
      input_path = "test/fixtures/digest/priv/static/"
      assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)

      digested_js_map_filename =
        assets_files(@output_path)
        |> Enum.find(&(&1 =~ ~r"app-#{@hash_regex}.js.map"))

      digested_js_filename =
        assets_files(@output_path)
        |> Enum.find(&(&1 =~ ~r"app-#{@hash_regex}.js"))

      digested_js = Path.join(@output_path, digested_js_filename) |> File.read!()
      refute digested_js =~ "app.js.map"
      assert digested_js =~ "#{digested_js_map_filename}"

      js = Path.join(@output_path, "app.js") |> File.read!()
      assert js =~ "app.js.map"
      refute js =~ "#{digested_js_map_filename}"
    end

    test "digests file url paths found within javascript mapping files" do
      input_path = "test/fixtures/digest/priv/static/"
      assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)

      digested_js_map_filename =
        assets_files(@output_path)
        |> Enum.find(&(&1 =~ ~r"app-#{@hash_regex}.js.map"))

      digested_js_filename =
        assets_files(@output_path)
        |> Enum.find(&(&1 =~ ~r"app-#{@hash_regex}.js"))

      digested_js_map =
        Path.join(@output_path, digested_js_map_filename)
        |> File.read!()

      refute digested_js_map =~ ~r"\"file\":\"app.js\""
      assert digested_js_map =~ ~r"#{digested_js_filename}"
    end

    test "does not digest assets within undigested files" do
      input_path = "test/fixtures/digest/priv/static/"
      assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)

      undigested_css =
        Path.join(@output_path, "css/app.css")
        |> File.read!()

      assert undigested_css =~ ~r"/phoenix\.png"
      assert undigested_css =~ ~r"\.\./images/relative\.png"
      refute undigested_css =~ ~r"/phoenix-#{@hash_regex}\.png"
      refute undigested_css =~ ~r"\.\./images/relative-#{@hash_regex}\.png"
    end

    test "digested sourcemaps and their asset share the same hash" do
      input_path = "test/fixtures/digest/priv/static/"
      assert :ok = Phoenix.Digester.compile(input_path, @output_path, true)

      json = Path.join(@output_path, "cache_manifest.json") |> json_read!()

      assert json["latest"]["app.js.map"] == json["latest"]["app.js"] <> ".map"
    end
  end

  describe "clean" do
    test "fails when the given path is invalid" do
      assert {:error, :invalid_path} = Phoenix.Digester.clean("nonexistent path", 3600, 2)
    end

    test "removes versions over the keep count" do
      manifest_path = "test/fixtures/digest/cleaner/cache_manifest.json"
      File.mkdir_p!(@output_path)
      File.cp(manifest_path, "#{@output_path}/cache_manifest.json")

      File.touch("#{@output_path}/app.css")
      File.touch("#{@output_path}/app-1.css")
      File.touch("#{@output_path}/app-1.css.gz")
      File.touch("#{@output_path}/app-2.css")
      File.touch("#{@output_path}/app-2.css.gz")
      File.touch("#{@output_path}/app-3.css")
      File.touch("#{@output_path}/app-3.css.gz")
      File.touch("#{@output_path}/manifest.json")
      File.touch("#{@output_path}/manifest.json.gz")
      File.touch("#{@output_path}/app.css")

      assert :ok = Phoenix.Digester.clean(@output_path, 3600, 1, @fake_now)
      output_files = assets_files(@output_path)

      assert "app.css" in output_files
      assert "app-3.css" in output_files
      assert "app-3.css.gz" in output_files
      assert "app-2.css" in output_files
      assert "app-2.css.gz" in output_files
      assert "manifest.json" in output_files
      assert "manifest.json.gz" in output_files
      refute "app-1.css" in output_files
      refute "app-1.css.gz" in output_files
    end

    test "removes files older than specified number of seconds" do
      manifest_path = "test/fixtures/digest/cleaner/cache_manifest.json"
      File.mkdir_p!(@output_path)
      File.cp(manifest_path, "#{@output_path}/cache_manifest.json")
      File.touch("#{@output_path}/app.css")
      File.touch("#{@output_path}/app-1.css")
      File.touch("#{@output_path}/app-1.css.gz")
      File.touch("#{@output_path}/app-2.css")
      File.touch("#{@output_path}/app-2.css.gz")
      File.touch("#{@output_path}/app-3.css")
      File.touch("#{@output_path}/app-3.css.gz")
      File.touch("#{@output_path}/manifest.json")
      File.touch("#{@output_path}/manifest.json.gz")
      File.touch("#{@output_path}/app.css")

      assert :ok = Phoenix.Digester.clean(@output_path, 1, 10, @fake_now)
      output_files = assets_files(@output_path)

      assert "app.css" in output_files
      assert "app-2.css" in output_files
      assert "app-2.css.gz" in output_files
      assert "app-3.css" in output_files
      assert "app-3.css.gz" in output_files
      assert "manifest.json" in output_files
      assert "manifest.json.gz" in output_files
      refute "app-1.css" in output_files
      refute "app-1.css.gz" in output_files
    end

    test "cleaning doesn't delete the latest even if the mtime is wrong" do
      manifest_path = "test/fixtures/digest/cleaner/latest_not_most_recent_cache_manifest.json"
      File.mkdir_p!(@output_path)
      File.cp(manifest_path, "#{@output_path}/cache_manifest.json")
      File.touch("#{@output_path}/app.css")
      File.touch("#{@output_path}/app-1.css")
      File.touch("#{@output_path}/app-1.css.gz")
      File.touch("#{@output_path}/app-2.css")
      File.touch("#{@output_path}/app-2.css.gz")
      File.touch("#{@output_path}/app-3.css")
      File.touch("#{@output_path}/app-3.css.gz")
      File.touch("#{@output_path}/manifest.json")
      File.touch("#{@output_path}/manifest.json.gz")
      File.touch("#{@output_path}/app.css")

      assert :ok = Phoenix.Digester.clean(@output_path, 3600, 1, @fake_now)
      output_files = assets_files(@output_path)

      assert "app.css" in output_files
      assert "app-3.css" in output_files
      assert "app-3.css.gz" in output_files
      assert "app-2.css" in output_files
      assert "app-2.css.gz" in output_files
      assert "manifest.json" in output_files
      assert "manifest.json.gz" in output_files
      refute "app-1.css" in output_files
      refute "app-1.css.gz" in output_files
    end

    test "cleaning updates cache manifest to remove cleaned files" do
      manifest_path = "test/fixtures/digest/cleaner/cache_manifest.json"
      File.mkdir_p!(@output_path)
      File.cp(manifest_path, "#{@output_path}/cache_manifest.json")
      File.touch("#{@output_path}/app.css")
      File.touch("#{@output_path}/app-1.css")
      File.touch("#{@output_path}/app-1.css.gz")
      File.touch("#{@output_path}/app-2.css")
      File.touch("#{@output_path}/app-2.css.gz")
      File.touch("#{@output_path}/app-3.css")
      File.touch("#{@output_path}/app-3.css.gz")
      File.touch("#{@output_path}/manifest.json")
      File.touch("#{@output_path}/manifest.json.gz")
      File.touch("#{@output_path}/app.css")

      assert :ok = Phoenix.Digester.clean(@output_path, 3600, 1, @fake_now)
      json = Path.join(@output_path, "cache_manifest.json") |> json_read!()
      refute json["digests"]["app-1.css"]
    end

    test "removes compressed versions from all static compressors" do
      add_digest_test_compressor()
      manifest_path = "test/fixtures/digest/cleaner/cache_manifest.json"
      File.mkdir_p!(@output_path)
      File.cp(manifest_path, "#{@output_path}/cache_manifest.json")
      File.touch("#{@output_path}/app.css")
      File.touch("#{@output_path}/app-1.css")
      File.touch("#{@output_path}/app-1.css.gz")
      File.touch("#{@output_path}/app-1.css.digest_test")
      File.touch("#{@output_path}/manifest.json")
      File.touch("#{@output_path}/manifest.json.gz")
      File.touch("#{@output_path}/manifest.json.digest_test")

      assert :ok = Phoenix.Digester.clean(@output_path, 1, 10, @fake_now)
      output_files = assets_files(@output_path)

      assert "app.css" in output_files
      assert "manifest.json" in output_files
      assert "manifest.json.gz" in output_files
      assert "manifest.json.digest_test" in output_files
      refute "app-1.css" in output_files
      refute "app-1.css.gz" in output_files
      refute "app-1.css.digest_test" in output_files
    end
  end

  describe "clean_all" do
    test "fails when the given path is invalid" do
      assert {:error, :invalid_path} = Phoenix.Digester.clean_all("nonexistent path")
    end

    test "no-op when the given path does not contain cache_manifest.json" do
      output_path = "test/fixtures/digest/priv/static/css"
      assert assets_files(output_path) == ["app.css"]
      assert :ok = Phoenix.Digester.clean_all(output_path)
      assert assets_files(output_path) == ["app.css"]
    end

    test "removes all compressed/compiled files including latest and manifest" do
      manifest_path = "test/fixtures/digest/cleaner/cache_manifest.json"
      File.mkdir_p!(@output_path)
      File.cp(manifest_path, "#{@output_path}/cache_manifest.json")
      File.touch("#{@output_path}/app.css")
      File.touch("#{@output_path}/app.css.gz")
      File.touch("#{@output_path}/app-1.css")
      File.touch("#{@output_path}/app-1.css.gz")
      File.touch("#{@output_path}/app-2.css")
      File.touch("#{@output_path}/app-2.css.gz")
      File.touch("#{@output_path}/app-3.css")
      File.touch("#{@output_path}/app-3.css.gz")
      File.touch("#{@output_path}/manifest.json")
      File.touch("#{@output_path}/manifest.json.gz")
      File.touch("#{@output_path}/app.css")

      assert :ok = Phoenix.Digester.clean_all(@output_path)
      output_files = assets_files(@output_path)

      assert "app.css" in output_files
      refute "app.css.gz" in output_files
      refute "app-3.css" in output_files
      refute "app-3.css.gz" in output_files
      refute "app-2.css" in output_files
      refute "app-2.css.gz" in output_files
      refute "app-1.css" in output_files
      refute "app-1.css.gz" in output_files
      assert "manifest.json" in output_files
      assert "manifest.json.gz" in output_files
      refute "cache_manifest.json" in output_files
    end

    test "removes compressed versions from all static compressors" do
      add_digest_test_compressor()
      manifest_path = "test/fixtures/digest/cleaner/cache_manifest.json"
      File.mkdir_p!(@output_path)
      File.cp(manifest_path, "#{@output_path}/cache_manifest.json")
      File.touch("#{@output_path}/app.css")
      File.touch("#{@output_path}/app.css.gz")
      File.touch("#{@output_path}/app.css.digest_test")
      File.touch("#{@output_path}/manifest.json")
      File.touch("#{@output_path}/manifest.json.gz")
      File.touch("#{@output_path}/manifest.json.digest_test")

      assert :ok = Phoenix.Digester.clean_all(@output_path)
      output_files = assets_files(@output_path)

      assert "app.css" in output_files
      refute "app.css.gz" in output_files
      refute "app.css.digest_test" in output_files
      assert "manifest.json" in output_files
      assert "manifest.json.gz" in output_files
      assert "manifest.json.digest_test" in output_files
      refute "cache_manifest.json" in output_files
    end
  end

  defp assets_files(path) do
    path
    |> Path.join("**/*")
    |> Path.wildcard()
    |> Enum.filter(&(!File.dir?(&1)))
    |> Enum.map(&Path.relative_to(&1, path))
  end

  defp now do
    :calendar.datetime_to_gregorian_seconds(:calendar.universal_time())
  end

  defp json_read!(path) do
    path
    |> File.read!()
    |> Phoenix.json_library().decode!()
  end

  defp put_source_date_epoch(value) do
    System.put_env("SOURCE_DATE_EPOCH", value)
    on_exit(fn -> System.delete_env("SOURCE_DATE_EPOCH") end)
  end

  defp add_digest_test_compressor() do
    compressors = Application.fetch_env!(:phoenix, :static_compressors)
    Application.put_env(:phoenix, :static_compressors, [DigestTestCompressor | compressors])
    on_exit(fn -> Application.put_env(:phoenix, :static_compressors, compressors) end)
  end
end

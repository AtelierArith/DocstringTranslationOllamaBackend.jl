using Test
using HTTP
using Sockets

ENV["OLLAMA_AUTOSTART"] = "false"
using DocstringTranslationOllamaBackend
const Backend = DocstringTranslationOllamaBackend

struct ByteStream <: IO
    io::IOBuffer
end
Base.eof(stream::ByteStream) = eof(stream.io)
Base.readavailable(stream::ByteStream) = read(stream.io, 1)

@testset "Stream termination" begin
    stream = ByteStream(IOBuffer("""{"response":"あ","done":true}\n"""))
    @test isnothing(Backend.read_stream(item -> item.response == "あ" && item.done, stream))
    consume = item -> item.done
    @test isnothing(Backend.read_stream(consume, IOBuffer("\n{\"done\":true}")))
    @test_throws EOFError Backend.read_stream(consume, IOBuffer("{\"done\":false}\n"))
    @test_throws ErrorException Backend.read_stream(consume, IOBuffer("{\"error\":\"failed\"}\n"))
end

@testset "Ollama API" begin
    function respond(req)
        if req.target == "/api/tags"
            return HTTP.Response(200, """{"models":[{"model":"test","size":1024}]}""")
        elseif req.target == "/api/pull"
            return HTTP.Response(200, """{"status":"success"}""")
        elseif req.target == "/api/chat"
            return HTTP.Response(200, """
                {"message":{"content":"日"},"done":false}
                {"message":{"content":"本語"},"done":true}
                """)
        end
        return HTTP.Response(404)
    end

    port, listener = listenany(ip"127.0.0.1", 0)
    server = HTTP.serve!(respond, listener; verbose = false)
    previous = Backend.default_model()
    try
        withenv("OLLAMA_BASE_URL" => "http://127.0.0.1:$port/") do
            @test haskey(listmodel(), "test")
            @test switchmodel!(:test) == "test"
            Backend.pull_model("new", devnull)
            result = Backend.translate_with_ollama_streaming("Japanese")
            @test strip(string(result)) == "日本語"
        end
    finally
        Backend.DEFAULT_MODEL[] = previous
        close(server)
    end
end

module DocstringTranslationOllamaBackend

using Base.Docs: DocStr, Binding
using REPL: find_readme
import REPL
using Markdown

using OrderedCollections
using HTTP
using JSON3
using ProgressMeter

ollama_url(endpoint) = rstrip(get(ENV, "OLLAMA_BASE_URL", "http://localhost:11434"), '/') * "/api/" * endpoint
const DEFAULT_MODEL = Ref{String}("translategemma:4b")
const DEFAULT_LANG = Ref{String}("English")

export @switchlang!, @revertlang!
export listmodel, switchmodel!

function delete_model!(model)
    try
        res = HTTP.delete(
            ollama_url("delete"),
            Dict("Content-Type" => "application/json", "Accept" => "application/json"),
            Dict("model" => model) |> JSON3.write,
        )
        if res.status == 200
            @info "Model has been deleted successfully"
        end
    catch e
        if e isa HTTP.Exceptions.HTTPError
            body = e.response.body |> JSON3.read
            @info body[:error] * "." * "Maybe $(model) already deleted?"
        end
    end
end

# Ollama sends one JSON object per line. Network reads can split a line
# anywhere, including in the middle of a UTF-8 character.
function read_stream(consume, io)
    line = IOBuffer()
    function consume_line()
        text = strip(String(take!(line)))
        isempty(text) && return false
        item = JSON3.read(text)
        haskey(item, :error) && error("Ollama: ", item.error)
        return consume(item)
    end
    while !eof(io)
        for byte in readavailable(io)
            if byte == 0x0a
                consume_line() && return
            else
                write(line, byte)
            end
        end
    end
    consume_line() && return
    throw(EOFError())
end

function post_stream(consume, endpoint, payload)
    headers = ["Content-Type" => "application/json", "Accept" => "application/x-ndjson"]
    HTTP.open("POST", ollama_url(endpoint), headers) do io
        write(io, JSON3.write(payload))
        HTTP.closewrite(io)
        response = HTTP.startread(io)
        response.status == 200 || error("Ollama HTTP status ", response.status)
        read_stream(consume, io)
    end
end

function pull_model(model, out::IO = stdout)
    @info "Pulling" model
    payload = Dict("model" => model, "insecure" => false, "stream" => true)
    current_digest = nothing
    progress = nothing
    post_stream("pull", payload) do item
        if item.status == "success"
            isnothing(progress) || finish!(progress)
            return true
        end
        if haskey(item, :total) && haskey(item, :digest)
            if current_digest != item.digest
                isnothing(progress) || finish!(progress)
                current_digest = item.digest
                progress = Progress(item.total; desc = item.status, output = out)
            end
            haskey(item, :completed) && update!(progress, item.completed)
        end
        return false
    end
end

function listmodel()
    res = HTTP.get(ollama_url("tags"))
    json_body = JSON3.read(res.body)
    @assert haskey(json_body, :models)
    name_size = map(sort(json_body[:models], lt = (x, y) -> x[:size] < y[:size])) do obj
        String(obj[:model]) => String(Base.format_bytes(obj[:size]))
    end
    OrderedDict(name_size...)
end

function switchlang!(lang::Union{String,Symbol})
    DEFAULT_LANG[] = String(lang)
end

"""
    @switchlang!(lang)

Modify the behavior of the `Docs.parsedoc(d::DocStr)` to insert translation engine.
"""
macro switchlang!(lang)
    @eval function Docs.parsedoc(d::DocStr)
        if d.object === nothing
            md = Docs.formatdoc(d)
            md.meta[:module] = d.data[:module]
            md.meta[:path] = d.data[:path]
            d.object = md
        end
        translate_with_ollama_streaming(d.object)
    end

    @eval function REPL.summarize(io::IO, m::Module, binding::Binding; nlines::Int = 200)
        readme_path = find_readme(m)
        public = Base.ispublic(binding.mod, binding.var) ? "public" : "internal"
        if isnothing(readme_path)
            println(io, "No docstring or readme file found for $public module `$m`.\n")
        else
            println(io, "No docstring found for $public module `$m`.")
        end
        exports = filter!(!=(nameof(m)), names(m))
        if isempty(exports)
            println(io, "Module does not have any public names.")
        else
            println(io, "# Public names")
            print(io, "  `")
            join(io, exports, "`, `")
            println(io, "`\n")
        end
        if !isnothing(readme_path)
            readme_lines = readlines(readme_path)
            isempty(readme_lines) && return  # don't say we are going to print empty file
            println(io, "# Displaying contents of readme found at `$(readme_path)`")
            translated_md =
                translate_with_ollama_streaming(join(first(readme_lines, nlines), '\n'))
            readme_lines = split(string(translated_md), '\n')
            for line in readme_lines
                println(io, line)
            end
        end
    end
    quote
        local _lang = $(esc(lang))
        switchlang!(_lang)
    end
end

"""
    @revertlang!

re-evaluate the original implementation for 
`Docs.parsedoc(d::DocStr)`
"""
macro revertlang!()
    switchlang!("English")
    @eval function Docs.parsedoc(d::DocStr)
        if d.object === nothing
            md = Docs.formatdoc(d)
            md.meta[:module] = d.data[:module]
            md.meta[:path] = d.data[:path]
            d.object = md
        end
        d.object
    end

    @eval function REPL.summarize(io::IO, m::Module, binding::Binding; nlines::Int = 200)
        readme_path = find_readme(m)
        public = Base.ispublic(binding.mod, binding.var) ? "public" : "internal"
        if isnothing(readme_path)
            println(io, "No docstring or readme file found for $public module `$m`.\n")
        else
            println(io, "No docstring found for $public module `$m`.")
        end
        exports = filter!(!=(nameof(m)), names(m))
        if isempty(exports)
            println(io, "Module does not have any public names.")
        else
            println(io, "# Public names")
            print(io, "  `")
            join(io, exports, "`, `")
            println(io, "`\n")
        end
        if !isnothing(readme_path)
            readme_lines = readlines(readme_path)
            isempty(readme_lines) && return  # don't say we are going to print empty file
            println(io, "# Displaying contents of readme found at `$(readme_path)`")
            for line in first(readme_lines, nlines)
                println(io, line)
            end
            length(readme_lines) > nlines &&
                println(io, "\n[output truncated to first $nlines lines]")
        end
    end
end

function revertlang!()
    DEFAULT_LANG[] = "English"
end

function switchmodel!(model::Union{String,Symbol})
    model = String(model)
    @info "Switching model to $(model)"
    if model ∉ keys(listmodel())
        pull_model(model)
    end
    DEFAULT_MODEL[] = string(model)
end

function default_model()
    return DEFAULT_MODEL[]
end

function default_lang()
    return DEFAULT_LANG[]
end

function postprocess_content(content::AbstractString)
    # Replace each match with the text wrapped in a math code block
    return replace(
        content,
        r":\$(.*?):\$"s => s"```math\1```",
        r"\$\$(.*?)\$\$"s => s"```math\1```",
    )
end

function default_system_promptfn(language::String = default_lang())
    prompt = """
Please provide a faithful translation of the following JuliaLang Markdown in $(language) line by line.
The translation should retain the formatting of the original Markdown.
Keep special characters such as "\$", "@", ",", ".", "[" or "]".
Keep contents quoted by "`"
Keep source code quoted by codefence, especially "math", "julia", "julia-repl" and "jldoctest" These codefences are special words.
Continue until the translation is complete.
Just return the result. Keep in mind only return a faithful translation in $(language).
"""
    return prompt
end

function translate_with_ollama(
    doc::Union{Markdown.MD,AbstractString},
    language::String = default_lang(),
    model::String = default_model(),
    system_promptfn::Function = default_system_promptfn,
)
    prompt = system_promptfn(language)
    chat_response = HTTP.post(
        ollama_url("chat"),
        Dict("Content-Type" => "application/json", "Accept" => "application/json"),
        Dict(
            "model" => model,
            "messages" => [
                Dict("role" => "system", "content" => prompt)
                Dict("role" => "user", "content" => """$(doc)""")
            ],
            "tools" => [],
            "stream" => false,
        ) |> JSON3.write,
    )
    chat_json_body = JSON3.read(chat_response.body)
    content = chat_json_body[:message][:content]
    # Post processing
    # The content may contains $$ ... $$
    docstr = postprocess_content(content)
    Markdown.parse(docstr)
end

function translate_with_ollama_streaming(
    doc::Union{Markdown.MD,AbstractString},
    language::String = default_lang(),
    model::String = default_model(),
    system_promptfn::Function = default_system_promptfn,
)
    payload = Dict(
        "model" => model,
        "messages" => [
            Dict("role" => "system", "content" => system_promptfn(language)),
            Dict("role" => "user", "content" => string(doc)),
        ],
        "tools" => [],
        "stream" => true,
    )
    parts = IOBuffer()
    post_stream("chat", payload) do item
        text = if haskey(item, :message)
            item.message.content
        elseif haskey(item, :response)
            item.response
        elseif item.done
            ""
        else
            error("Missing content in Ollama chat response")
        end
        print(text)
        write(parts, text)
        return item.done
    end
    println()
    return Markdown.parse(postprocess_content(String(take!(parts))))
end

function __init__()
    get(ENV, "OLLAMA_AUTOSTART", "true") == "false" && return
    @info "Launch ollama with \"ollama serve\" command"

    outbuf = IOBuffer()
    errbuf = IOBuffer()
    launchcmd = `ollama serve`
    @async begin
        try
            _ = run(pipeline(launchcmd, stdout = outbuf, stderr = errbuf), wait = true)
        catch e
            if e isa ProcessFailedException
                if occursin("address already in use", String(take!(errbuf)))
                    @info "Ollama is running"
                else
                    error("$(launchcmd) failed")
                end
            else
                rethrow(e)
            end
        end
        model = default_model()
        if model ∉ keys(listmodel())
            pull_model(model)
        end
    end

    @info "Done"
    println()
end

end # module DocstringTranslationOllamaBackend

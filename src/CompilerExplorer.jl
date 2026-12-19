module CompilerExplorer

using InteractiveUtils

const _ARGS = "<input_code> <output_path> [--format=<fmt>] [--optimize=<opt>] [--verbose]"
# Note: `_OPTIONS` is used in the docstring of `generate_code`, so if you change the value
# of the constant make sure the docstring is still generated correctly.
const _OPTIONS = """
  --format=<fmt>           Set output format (One of "lowered", "typed", "warntype", "llvm", "native") [default: native]
  --optimize={true*|false} Controls whether "llvm" or "typed" output should be optimized or not [default: true]
  --verbose                Prints some process info
"""

_doc(name) = """Julia wrapper for Compiler Explorer.

Usage:
  $(name) $(_ARGS)
  $(name) --help

Options:
  -h --help                Show this screen.
$(_OPTIONS)
"""

struct Arguments
    format::String
    debuginfo::Symbol
    optimize::Bool
    verbose::Bool
    input_file::String
    output_path::String
end

function _parse_arguments(ARGS)
    print_docs() = println(_doc(PROGRAM_FILE))

    if first(ARGS) == "--"
        popfirst!(ARGS)
    end

    format = "native"
    debuginfo = :source
    optimize = true
    verbose = false
    show_help = false
    arg_parser_error = false
    positional_ARGS = String[]

    for x in ARGS
        if startswith(x, "--format=")
            format = x[10:end]
        elseif startswith(x, "--optimize=")
            # Do not error out if we can't parse the option
            optimize = something(tryparse(Bool, x[12:end]), true)
        elseif x == "--verbose"
            verbose = true
        elseif x == "--help" || x == "-h"
            show_help = true
        elseif !startswith(x, "-")
            push!(positional_ARGS, x)
        else
            arg_parser_error = true
            println("Unknown argument ", x)
        end
    end

    if show_help
        print_docs()
        exit(Int(arg_parser_error)) # exit(1) if failed to parse
    end

    if length(positional_ARGS) != 2
        arg_parser_error = true
        println("Expected two position args", positional_ARGS)
    end

    if arg_parser_error
        print_docs()
        exit(1)
    end

    input_file = popfirst!(positional_ARGS)
    output_path = popfirst!(positional_ARGS)

    return Arguments(format, debuginfo, optimize, verbose, input_file, output_path)
end

# Codegen parameters for the "llvm-module" and "native" formats.  With kind==1 we get full
# debug info:
# <https://github.com/JuliaLang/julia/blob/bf9079afb05829f51e60db888cb29a7c45296ee1/base/reflection.jl#L1393>.
# Also hide the safepoint on entry.
function _codegen_params()
    kwargs = (; debug_info_kind=Cint(1), safepoint_on_entry=false, debug_info_level=Cint(2))
    # Julia v1.14+ can emit only a line table for the outermost frame, without the scopes
    # of the inlined frames.  Compiler Explorer follows `inlinedAt` to map inlined code
    # to the user's source, so ask for the scopes explicitly.
    if :debug_info_inline_scopes in fieldnames(Base.CodegenParams)
        kwargs = (; kwargs..., debug_info_inline_scopes=true)
    end
    return Base.CodegenParams(; kwargs...)
end

# Julia v1.14+ stores the index of the statement, and not a source column, in the column of
# a debug location.  Its backtraces use this index to rebuild the inlined frames from the
# `Core.DebugInfo` of the code.  Compiler Explorer would use the index as a column of the
# source line, so the functions below replace it with the source column of the statement
# when the `Core.DebugInfo` has one (this needs code lowered by JuliaLowering), and remove
# it when it does not.

# `Core.DebugInfo` of the optimized code of the method, or `nothing` if not available.
function _debuginfo(@nospecialize(fun), @nospecialize(types))
    @static if isdefined(Base.StackTraces, :_add_di_frames!) && hasfield(Base.StackTraces.StackFrame, :debuginfo)
        try
            src = Base.invokelatest(InteractiveUtils.code_typed, fun, types; optimize=true, debuginfo=:source)[1].first
            return src.debuginfo
        catch
        end
    end
    return nothing
end

# `(line, column)` of all frames of the statement with index `pc`, outermost frame first.
# The column is not positive when the debug info has no column.  The result is empty when
# the frames are not available.
function _statement_frames(debuginfo, pc::Int)
    locations = Tuple{Int,Int}[]
    debuginfo === nothing && return locations
    @static if isdefined(Base.StackTraces, :_add_di_frames!) && hasfield(Base.StackTraces.StackFrame, :debuginfo)
        try
            frames = Base.StackTraces.StackFrame[]
            Base.StackTraces._add_di_frames!(frames, UInt64(0), debuginfo, pc)
            for frame in frames
                line, column = @ccall jl_cdi_firstxy(frame.debuginfo::Any, frame.pc::Int32)::NTuple{2,Int32}
                push!(locations, (Int(line), Int(column)))
            end
        catch
            empty!(locations)
        end
    end
    return locations
end

const _DILOCATION = r"^(!\d+) = !DILocation\(line: (\d+)(?:, column: (\d+))?(, scope: !\d+(?:, inlinedAt: (!\d+))?\))$"m

function _fix_llvm_columns(ir::AbstractString, debuginfo)
    # Metadata id => (line, statement index, id of the call site)
    locations = Dict{String,Tuple{Int,Int,Union{Nothing,String}}}()
    for m in eachmatch(_DILOCATION, ir)
        pc = m[3] === nothing ? 0 : parse(Int, m[3])
        locations[m[1]] = (parse(Int, m[2]), pc, m[5] === nothing ? nothing : String(m[5]))
    end
    # Metadata id => source column.  Codegen puts the statement index on the innermost
    # frame only, so follow `inlinedAt` to give a column to the call sites too.  Different
    # statements can share a call site: keep its column only if they agree (0 otherwise).
    columns = Dict{String,Int}()
    for (id, (_, pc, _)) in locations
        pc > 0 || continue
        frames = _statement_frames(debuginfo, pc)
        i = length(frames)
        while id !== nothing && haskey(locations, id) && i >= 1
            line, column = frames[i]
            if line == locations[id][1] && column > 0
                columns[id] = get(columns, id, column) == column ? column : 0
            end
            id = locations[id][3]
            i -= 1
        end
    end
    return replace(ir, _DILOCATION => function (location)
        m = match(_DILOCATION, location)
        column = get(columns, m[1], 0)
        return string(m[1], " = !DILocation(line: ", m[2], column > 0 ? ", column: $(column)" : "", m[4])
    end)
end

const _LOC_DIRECTIVE = r"^(\s*\.loc\s+\d+\s+(\d+)\s+)(\d+)(.*)$"m

function _fix_asm_columns(asm::AbstractString, debuginfo)
    return replace(asm, _LOC_DIRECTIVE => function (directive)
        m = match(_LOC_DIRECTIVE, directive)
        line = parse(Int, m[2])
        pc = parse(Int, m[3])
        column = 0
        if pc > 0
            # A `.loc` directive has the location of the innermost frame.
            frames = _statement_frames(debuginfo, pc)
            if !isempty(frames) && frames[end][1] == line && frames[end][2] > 0
                column = frames[end][2]
            end
        end
        # The comment of the directive repeats the location.
        comment = replace(m[4], Regex(":$(line):$(pc)\\b") => ":$(line):$(column)"; count=1)
        return string(m[1], column, comment)
    end)
end

function _generate_code(m::Module, args::Arguments; verbose_io::IO=stdout)
    # Include user code into module
    Base.include(m, args.input_file)

    # Find functions and method specializations
    m_methods = Any[]
    # `Base.invokelatest` is needed for <https://github.com/JuliaLang/julia/issues/58286>.
    for name in Base.invokelatest(names, m; all=true, imported=true)
        local fun = Base.invokelatest(getfield, m, name)
        if fun isa Function
            if args.verbose
                println(verbose_io, "Function: ", fun)
            end
            # only show methods found in input module
            for me in methods(fun, m)
                # In julia v1.7-1.9 `me.specializations` is always a `Core.SimpleVector`, but in
                # Julia v1.10+ it can also be a single instance of `Core.MethodInstance`, which
                # isn't iterable, so we put it in a tuple to be able to do the for loop below.
                specs = if me.specializations isa Core.SimpleVector
                    me.specializations
                elseif me.specializations isa Core.MethodInstance
                    (me.specializations,)
                else
                    error("Cannot handle specializations of type $(typeof(me.specializations))")
                end
                for s in specs
                    if s != nothing
                        spec_types = s.specTypes
                        # In case of a parametric type, see https://docs.julialang.org/en/v1/devdocs/types/#UnionAll-types
                        while typeof(spec_types) == UnionAll
                            spec_types = spec_types.body
                        end
                        me_types = getindex(spec_types.parameters, 2:length(spec_types.parameters))
                        push!(m_methods, (fun, me_types, me))
                        if args.verbose
                            println(verbose_io, "    Method types: ", me_types)
                        end
                    end
                end
            end
        end
    end

    # open output file
    open(args.output_path, "w") do io
        # For all found methods
        for (me_fun, me_types, me) in m_methods
            if args.format == "typed"
                ir, retval = InteractiveUtils.code_typed(me_fun, me_types; optimize=args.optimize, debuginfo=args.debuginfo)[1]
                Base.IRShow.show_ir(io, ir)
            elseif args.format == "lowered"
                cl = Base.code_lowered(me_fun, me_types; debuginfo=args.debuginfo)
                print(io, cl)
            elseif args.format == "llvm"
                InteractiveUtils.code_llvm(io, me_fun, me_types; optimize=args.optimize, debuginfo=args.debuginfo)
            elseif args.format == "llvm-module"
                @static if VERSION >= v"1.11.0-"
                    # Only in Julia v1.11+ `code_llvm` exposes codegen parameters.
                    ir = sprint() do buf
                        InteractiveUtils.code_llvm(buf, me_fun, me_types; optimize=args.optimize, debuginfo=:source, raw=true, dump_module=true, params=_codegen_params())
                    end
                    print(io, _fix_llvm_columns(ir, _debuginfo(me_fun, me_types)))
                else
                    InteractiveUtils.code_llvm(io, me_fun, me_types; optimize=args.optimize, debuginfo=:source, raw=true, dump_module=true)
                end
            elseif args.format == "native"
                # In Julia v1.10- `code_native` doesn't expose codegen parameters.
                @static if VERSION >= v"1.11.0-"
                    asm = sprint() do buf
                        InteractiveUtils.code_native(buf, me_fun, me_types; debuginfo=args.debuginfo, params=_codegen_params())
                    end
                    print(io, _fix_asm_columns(asm, _debuginfo(me_fun, me_types)))
                else
                    InteractiveUtils.code_native(io, me_fun, me_types; debuginfo=args.debuginfo)
                end
            elseif args.format == "warntype"
                Base.invokelatest(InteractiveUtils.code_warntype, io, me_fun, me_types; debuginfo=args.debuginfo)
            end
            # Add extra newline, because some of the above tools don't add a final newline,
            # and when we have multiple functions to be shown, they'd be mixed up.
            println(io)
        end
    end
end

"""
    generate_code()

This function is supposed to be called in a script, which takes the following arguments

    $(_ARGS)

with the following meanings:
$("* " * join(replace.(split(CompilerExplorer._OPTIONS, '\n'), r"(^ +)(--\S+)" => s"\1`\2`"), "\n* ", ""))
"""
function generate_code()
    _generate_code(Module(:Godbolt), _parse_arguments(ARGS))
end

precompile(_generate_code, (Module, Arguments))

end

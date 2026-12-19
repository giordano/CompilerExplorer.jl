using CompilerExplorer: _generate_code, Arguments
using Test

@testset "CompilerExplorer" begin
    mktempdir() do dir
        @testset for format in ("lowered", "typed", "warntype", "llvm", "llvm-module", "native"),
                     optimize in (true, false),
                     verbose in (true, false),
                     input in ("axpy", "square")
            input_file = joinpath(@__DIR__, "input-$(input).jl")
            output_file = tempname(dir)
            debuginfo = :source
            args = Arguments(format, debuginfo, optimize, verbose, input_file, output_file)
            _generate_code(Module(), args; verbose_io=devnull)
            output_file = tempname(dir)
            @test success(`$(Base.julia_cmd()) --startup-file=no $(joinpath(@__DIR__, "julia_wrapper.jl")) $(input_file) $(output_file)`)
            @test !isempty(readchomp(output_file))
        end

        @testset "debug locations" begin
            input_file = joinpath(@__DIR__, "input-columns.jl")
            m = Module()
            function output(format)
                output_file = tempname(dir)
                _generate_code(m, Arguments(format, :source, true, false, input_file, output_file); verbose_io=devnull)
                return read(output_file, String)
            end
            ir = output("llvm-module")
            asm = output("native")
            # Line => column of the debug locations in the input file.
            ir_columns = Dict(parse(Int, m[1]) => parse(Int, m[2]) for m in eachmatch(r"!DILocation\(line: (\d+), column: (\d+), scope: !\d+\)", ir))
            asm_columns = Dict(parse(Int, m[1]) => parse(Int, m[2]) for m in eachmatch(r"\.loc\s+1\s+(\d+)\s+(\d+)", asm))
            # Source columns are only available with the debug info of JuliaLowering.
            has_columns = VERSION >= v"1.14.0-" && first(methods(Base.invokelatest(getfield, m, :columns))).debuginfo.linetable isa String
            if has_columns
                # `y = Base.mul_int(x, x)` and `y = x * x` start at column 5, the value
                # of `return y` at column 12.
                @test ir_columns == Dict(2 => 5, 3 => 12, 7 => 5, 8 => 12)
                @test asm_columns[2] == 5 && asm_columns[3] == 12 && asm_columns[8] == 12
                @test all(in((0, 5, 12)), values(asm_columns))
            else
                # No statement index in the column of a debug location.
                @test isempty(ir_columns)
                @test all(==(0), values(asm_columns))
            end
            if VERSION >= v"1.11.0-"
                @test !isempty(asm_columns)
                # `x * x` is inlined from `int.jl`, and its call site is in the input.
                @test occursin(r"!DILocation\(line: \d+(, column: \d+)?, scope: !\d+, inlinedAt: !\d+\)", ir)
            end
        end
    end
end

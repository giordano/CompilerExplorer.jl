function columns(x::Int32)
    y = Base.mul_int(x, x)
    return y
end

function inlined(x::Int32)
    y = x * x
    return y
end

precompile(columns, (Int32,))
precompile(inlined, (Int32,))

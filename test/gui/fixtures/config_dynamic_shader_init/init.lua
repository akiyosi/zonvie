-- Fixture for visual/shader_dynamic_init: a chain defined and selected while
-- init.lua runs must be what the first frames draw. The path is resolved from
-- this file, since a frontend may start nvim in another working directory.
local here = debug.getinfo(1, 'S').source:sub(2):match('^(.*)[/\\][^/\\]*$')
zonvie.shader.define('green', { paths = { here .. '/../shaders/solid_green.glsl' } })
zonvie.shader.use('green')

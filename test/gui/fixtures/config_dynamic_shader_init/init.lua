-- Fixture for visual/shader_dynamic_init: a chain defined and selected while
-- init.lua runs must be what the first frames draw. The path is relative to
-- the working directory, which the GUI driver leaves at the repository root.
zonvie.shader.define('green', { paths = { 'test/gui/fixtures/shaders/solid_green.glsl' } })
zonvie.shader.use('green')

# frozen_string_literal: true

require_relative "metaco/version"

if RUBY_PLATFORM.include?("darwin")
  require "metaco/metaco"
  module Metaco
    def self.texture_create(handle, width, height, bytes, filter: :linear, wrap: :clamp)
      raise ArgumentError, "filter must be :linear" unless filter == :linear
      raise ArgumentError, "wrap must be :clamp" unless wrap == :clamp

      texture_create_native(handle, width, height, bytes)
    end

    def self.read_pixels(handle, source: :compute)
      read_pixels_native(handle, source)
    end
  end
else
  module Metaco
    def self.init(activate: true)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.window_create(_w, _h, _t, resizable: false, high_dpi: false, visible: true)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.window_destroy(_handle)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.window_set_title(_handle, _title)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.window_set_size(_handle, _width, _height)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.window_set_cursor_visible(_handle, _visible)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.window_set_mouse_captured(_handle, _captured)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.window_set_fullscreen(_handle, _fullscreen)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.window_fullscreen?(_handle)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.set_pixels(_handle, _data, _w, _h)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.present(_handle)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.poll_events(_handle, timeout: 0.001)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.should_close?(_handle)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.clipboard_text
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.clipboard_text=(_text)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.metal_compute_available?(_handle)
      false
    end

    def self.has_compute_shader?(_handle)
      false
    end

    def self.compile_compute_shader(_handle, _source)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.dispatch_compute(_handle, _uniforms)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.present_compute(_handle)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.texture_create(_handle, _width, _height, _bytes, filter: :linear, wrap: :clamp)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.texture_update(_texture, _bytes)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.texture_destroy(_texture)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.bind_compute_texture(_handle, _index, _texture)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.read_pixels(_handle, source: :compute)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.window_size(_handle)
      raise LoadError, "Metaco is only available on macOS"
    end

    def self.framebuffer_size(_handle)
      raise LoadError, "Metaco is only available on macOS"
    end
  end
end

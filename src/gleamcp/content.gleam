//// Content blocks: the unstructured payloads of tool results and prompt
//// messages. Text, images, audio, links to resources, and embedded
//// resource contents.

import gleam/json.{type Json}
import gleam/option.{Some}
import gleamcp/resource

pub type Content {
  /// Plain text for the model or user.
  Text(text: String)
  /// Base64-encoded image data.
  Image(data: String, mime_type: String)
  /// Base64-encoded audio data.
  Audio(data: String, mime_type: String)
  /// A link to a resource this server can read. Links returned by tools are
  /// not required to appear in `resources/list`.
  Link(resource: resource.Resource)
  /// Resource contents embedded directly in the result.
  Embedded(contents: resource.Contents)
}

pub fn text(text: String) -> Content {
  Text(text)
}

pub fn image(base64_data: String, mime_type: String) -> Content {
  Image(base64_data, mime_type)
}

pub fn audio(base64_data: String, mime_type: String) -> Content {
  Audio(base64_data, mime_type)
}

pub fn link(resource: resource.Resource) -> Content {
  Link(resource)
}

pub fn embedded(contents: resource.Contents) -> Content {
  Embedded(contents)
}

@internal
pub fn encode(content: Content) -> Json {
  case content {
    Text(text) ->
      json.object([#("type", json.string("text")), #("text", json.string(text))])
    Image(data, mime_type) ->
      json.object([
        #("type", json.string("image")),
        #("data", json.string(data)),
        #("mimeType", json.string(mime_type)),
      ])
    Audio(data, mime_type) ->
      json.object([
        #("type", json.string("audio")),
        #("data", json.string(data)),
        #("mimeType", json.string(mime_type)),
      ])
    Link(res) ->
      [
        Some(#("type", json.string("resource_link"))),
        Some(#("uri", json.string(res.uri))),
        Some(#("name", json.string(res.name))),
        option.map(res.title, fn(t) { #("title", json.string(t)) }),
        option.map(res.description, fn(d) { #("description", json.string(d)) }),
        option.map(res.mime_type, fn(m) { #("mimeType", json.string(m)) }),
        option.map(res.size, fn(n) { #("size", json.int(n)) }),
      ]
      |> option.values
      |> json.object
    Embedded(contents) ->
      json.object([
        #("type", json.string("resource")),
        #("resource", resource.encode_contents(contents)),
      ])
  }
}

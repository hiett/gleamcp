//// Resources: context and data a server exposes for the user or model.

import gleam/json.{type Json}
import gleam/option.{type Option, None, Some}

/// A resource the server can read, addressed by URI.
pub type Resource {
  Resource(
    uri: String,
    name: String,
    title: Option(String),
    description: Option(String),
    mime_type: Option(String),
    size: Option(Int),
  )
}

/// An RFC 6570 URI template describing a family of resources.
pub type Template {
  Template(
    uri_template: String,
    name: String,
    title: Option(String),
    description: Option(String),
    mime_type: Option(String),
  )
}

/// The contents of a resource: text, or base64-encoded binary data.
pub type Contents {
  TextContents(uri: String, mime_type: Option(String), text: String)
  BlobContents(uri: String, mime_type: Option(String), blob: String)
}

pub fn new(uri uri: String, name name: String) -> Resource {
  Resource(
    uri:,
    name:,
    title: None,
    description: None,
    mime_type: None,
    size: None,
  )
}

pub fn title(resource: Resource, title: String) -> Resource {
  Resource(..resource, title: Some(title))
}

pub fn description(resource: Resource, description: String) -> Resource {
  Resource(..resource, description: Some(description))
}

pub fn mime_type(resource: Resource, mime_type: String) -> Resource {
  Resource(..resource, mime_type: Some(mime_type))
}

pub fn size(resource: Resource, size: Int) -> Resource {
  Resource(..resource, size: Some(size))
}

pub fn new_template(
  uri_template uri_template: String,
  name name: String,
) -> Template {
  Template(
    uri_template:,
    name:,
    title: None,
    description: None,
    mime_type: None,
  )
}

pub fn template_description(
  template: Template,
  description: String,
) -> Template {
  Template(..template, description: Some(description))
}

pub fn template_mime_type(template: Template, mime_type: String) -> Template {
  Template(..template, mime_type: Some(mime_type))
}

/// Text contents for the given resource URI.
pub fn text(uri: String, text: String) -> Contents {
  TextContents(uri, None, text)
}

/// Base64-encoded binary contents for the given resource URI.
pub fn blob(uri: String, base64_data: String, mime_type: String) -> Contents {
  BlobContents(uri, Some(mime_type), base64_data)
}

pub fn contents_mime_type(contents: Contents, mime_type: String) -> Contents {
  case contents {
    TextContents(uri, _, text) -> TextContents(uri, Some(mime_type), text)
    BlobContents(uri, _, blob) -> BlobContents(uri, Some(mime_type), blob)
  }
}

fn str_field(name: String, value: String) -> #(String, Json) {
  #(name, json.string(value))
}

@internal
pub fn encode(resource: Resource) -> Json {
  [
    Some(str_field("uri", resource.uri)),
    Some(str_field("name", resource.name)),
    option.map(resource.title, str_field("title", _)),
    option.map(resource.description, str_field("description", _)),
    option.map(resource.mime_type, str_field("mimeType", _)),
    option.map(resource.size, fn(size) { #("size", json.int(size)) }),
  ]
  |> option.values
  |> json.object
}

@internal
pub fn encode_template(template: Template) -> Json {
  [
    Some(str_field("uriTemplate", template.uri_template)),
    Some(str_field("name", template.name)),
    option.map(template.title, str_field("title", _)),
    option.map(template.description, str_field("description", _)),
    option.map(template.mime_type, str_field("mimeType", _)),
  ]
  |> option.values
  |> json.object
}

@internal
pub fn encode_contents(contents: Contents) -> Json {
  let #(uri, mime_type, payload) = case contents {
    TextContents(uri, mime_type, text) -> #(
      uri,
      mime_type,
      str_field("text", text),
    )
    BlobContents(uri, mime_type, blob) -> #(
      uri,
      mime_type,
      str_field("blob", blob),
    )
  }
  [
    Some(str_field("uri", uri)),
    option.map(mime_type, str_field("mimeType", _)),
    Some(payload),
  ]
  |> option.values
  |> json.object
}

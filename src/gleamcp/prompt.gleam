//// Prompts: templated messages and workflows servers offer to users.

import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleamcp/content.{type Content}

pub type Argument {
  Argument(name: String, description: Option(String), required: Bool)
}

pub type Prompt {
  Prompt(
    name: String,
    title: Option(String),
    description: Option(String),
    arguments: List(Argument),
  )
}

pub type Role {
  User
  Assistant
}

pub type Message {
  Message(role: Role, content: Content)
}

/// What `prompts/get` returns: an optional description and the templated
/// messages.
pub type PromptResult {
  PromptResult(description: Option(String), messages: List(Message))
}

pub fn new(name: String) -> Prompt {
  Prompt(name:, title: None, description: None, arguments: [])
}

pub fn title(prompt: Prompt, title: String) -> Prompt {
  Prompt(..prompt, title: Some(title))
}

pub fn description(prompt: Prompt, description: String) -> Prompt {
  Prompt(..prompt, description: Some(description))
}

/// Add a required argument.
pub fn argument(prompt: Prompt, name: String, description: String) -> Prompt {
  let arg = Argument(name:, description: Some(description), required: True)
  Prompt(..prompt, arguments: list.append(prompt.arguments, [arg]))
}

/// Add an optional argument.
pub fn optional_argument(
  prompt: Prompt,
  name: String,
  description: String,
) -> Prompt {
  let arg = Argument(name:, description: Some(description), required: False)
  Prompt(..prompt, arguments: list.append(prompt.arguments, [arg]))
}

pub fn user(content: Content) -> Message {
  Message(User, content)
}

pub fn assistant(content: Content) -> Message {
  Message(Assistant, content)
}

pub fn result(messages: List(Message)) -> PromptResult {
  PromptResult(description: None, messages:)
}

pub fn result_description(
  result: PromptResult,
  description: String,
) -> PromptResult {
  PromptResult(..result, description: Some(description))
}

fn str_field(name: String, value: String) -> #(String, Json) {
  #(name, json.string(value))
}

@internal
pub fn encode(prompt: Prompt) -> Json {
  let arguments = case prompt.arguments {
    [] -> None
    args -> Some(#("arguments", json.array(args, encode_argument)))
  }
  [
    Some(str_field("name", prompt.name)),
    option.map(prompt.title, str_field("title", _)),
    option.map(prompt.description, str_field("description", _)),
    arguments,
  ]
  |> option.values
  |> json.object
}

fn encode_argument(argument: Argument) -> Json {
  [
    Some(str_field("name", argument.name)),
    option.map(argument.description, str_field("description", _)),
    Some(#("required", json.bool(argument.required))),
  ]
  |> option.values
  |> json.object
}

@internal
pub fn encode_message(message: Message) -> Json {
  let role = case message.role {
    User -> "user"
    Assistant -> "assistant"
  }
  json.object([
    #("role", json.string(role)),
    #("content", content.encode(message.content)),
  ])
}

/// The result's protocol fields, ready for the server's response envelope.
@internal
pub fn result_fields(result: PromptResult) -> List(#(String, Json)) {
  [
    option.map(result.description, str_field("description", _)),
    Some(#("messages", json.array(result.messages, encode_message))),
  ]
  |> option.values
}

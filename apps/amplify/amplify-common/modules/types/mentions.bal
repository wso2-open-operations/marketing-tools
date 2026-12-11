// Copyright (c) 2026 WSO2 LLC. (https://www.wso2.com).
//
// WSO2 LLC. licenses this file to you under the Apache License,
// Version 2.0 (the "License"); you may not use this file except
// in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing,
// software distributed under the License is distributed on an
// "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
// KIND, either express or implied. See the License for the
// specific language governing permissions and limitations
// under the License.

// Mention tokens in an employee's text (own posts, repost thoughts). The portal writes a tag as
// `@[<label>](amplify:person:<employeeId>)` or `@[<label>](amplify:org)`; amplify-jobs swaps each one for a LinkedIn
// mention when it publishes, only for colleagues who allow it (ADR-052). Approach informed by #289 (BechtelCanDoIt).

import ballerina/lang.regexp;

# Most mentions in one post or one repost's thoughts.
public const int MENTION_MAX_COUNT = 5;
# Mention ref kind for a colleague, followed by `:` and the employee id.
public const string MENTION_PERSON = "person";
# Mention ref for the company page.
public const string MENTION_ORG = "org";

# A mention token found in text.
public type MentionToken record {|
    # Text the employee saw (used for length, and as plain text when the mention can't be resolved)
    string label;
    # `person:<employeeId>` or `org`
    string ref;
    # Start of the token (code points)
    int startIndex;
    # End of the token, exclusive
    int endIndex;
|};

# Longest label a mention token carries (`MENTION_TOKEN`).
public const int MENTION_LABEL_MAX_LENGTH = 100;

final regexp:RegExp MENTION_TOKEN =
    re `@\[([^\[\]\r\n]{1,100})\]\(amplify:(person:[A-Za-z0-9._@+\-]{1,255}|org)\)`;

# Mention tokens in text, in order.
#
# + text - Text with mention tokens
# + return - Tokens
public isolated function mentionTokens(string text) returns MentionToken[] {
    MentionToken[] tokens = [];
    foreach regexp:Groups groups in MENTION_TOKEN.findAllGroups(text) {
        regexp:Span whole = groups[0];
        regexp:Span? label = groups[1];
        regexp:Span? ref = groups[2];
        if label is regexp:Span && ref is regexp:Span {
            tokens.push({label: label.substring().trim(), ref: ref.substring(), startIndex: whole.startIndex,
                endIndex: whole.endIndex});
        }
    }
    return tokens;
}

# Text as a reader sees it: each mention token replaced by its label. Lengths, minimums and required words are
# checked on this.
#
# + text - Text with mention tokens
# + return - Visible text
public isolated function visibleText(string text) returns string {
    string out = "";
    int cursor = 0;
    foreach MentionToken token in mentionTokens(text) {
        out += text.substring(cursor, token.startIndex) + token.label;
        cursor = token.endIndex;
    }
    return out + text.substring(cursor);
}

# The employee id a person ref names.
#
# + ref - `person:<employeeId>` or `org`
# + return - The employee id, or `()` for the company page
public isolated function mentionedEmployee(string ref) returns string? =>
    ref.startsWith(MENTION_PERSON + ":") ? ref.substring(MENTION_PERSON.length() + 1) : ();

# A name as a mention token's label: brackets and line breaks (which a label can't hold) become spaces, runs of
# spaces one, at most `MENTION_LABEL_MAX_LENGTH` characters.
#
# + name - Name
# + return - The label, or `()` when nothing is left
public isolated function mentionLabel(string name) returns string? {
    string clean = re `\s+`.replaceAll(re `[\[\]\r\n]`.replaceAll(name, " "), " ").trim();
    if clean.length() > MENTION_LABEL_MAX_LENGTH {
        clean = clean.substring(0, MENTION_LABEL_MAX_LENGTH).trim();
    }
    return clean == "" ? () : clean;
}

# Text with each mention token's label replaced by the name it will be published with, so length and wording rules
# check what readers will see. A token whose ref has no name in `names` keeps its label.
#
# + text - Text with mention tokens
# + names - Published name by token ref
# + return - The text with those labels
public isolated function withMentionLabels(string text, map<string> names) returns string {
    string out = "";
    int cursor = 0;
    foreach MentionToken token in mentionTokens(text) {
        string? named = names[token.ref];
        string? label = named is string ? mentionLabel(named) : ();
        out += text.substring(cursor, token.startIndex);
        out += label is string ? string `@[${label}](amplify:${token.ref})` : text.substring(token.startIndex,
                token.endIndex);
        cursor = token.endIndex;
    }
    return out + text.substring(cursor);
}

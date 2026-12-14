import Foundation

/// A synthetic bearer shaped like the web client's; no real value appears in tests.
let syntheticBearer = "AAAAAAAAAAAAAAAAAAAAASYNTHETIC%3DSyntheticToken0123456789abcdef"
let syntheticScriptURL = URL(
  string: "https://abs.twimg.com/responsive-web/client-web/main.0123abcd.js")!
/// The main script text that carries `syntheticBearer`.
let syntheticBearerScript = #"x=1;F=()=>"Bearer "# + syntheticBearer + #"";"#

/// A home document naming `scripts` and, unless `user` is nil, the session user. With `decoys`,
/// a decoy user ID and braces inside strings come before the session.
func syntheticHomePage(
  user: String? = "100001", scripts: [URL] = [syntheticScriptURL], decoys: Bool = true
) -> String {
  let decoy: String =
    #""entities":{"users":{"entities":{"9":{"user_id":"9"}}}},"#
    + #""note":"a } brace { in text \" and quote","session":{"country":"US","#
  let opening: String = #"window.__INITIAL_STATE__={"# + (decoys ? decoy : #""session":{"#)
  let state: String =
    user.map { opening + #""user_id":""# + $0 + #""}};window.__META_DATA__={};"# } ?? ""
  let tags = scripts.map { #"<script src=""# + $0.absoluteString + #"" nonce="n"></script>"# }
  return "<html><head>" + tags.joined() + "</head><body><script>" + state
    + "</script></body></html>"
}

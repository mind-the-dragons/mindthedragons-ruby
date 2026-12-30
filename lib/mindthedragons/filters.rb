# frozen_string_literal: true

# The filters that decide what may leave the customer's server.
#
# They run on the customer's server and are the last thing a value passes before it is sent. The
# ingest service has the same filters, and so has the Hatchling for every other language. All of
# them are checked against the same lists of cases (test/cases), so they cannot drift apart. A
# change here must be made there too.
#
# The patterns keep to plain ASCII for what a digit and a word are, and use "\A" and "\z" for the
# ends of a text, so that every language reads a text the same way.

module MindTheDragons
  module Filters
    module_function

    # The filter never looks at more than this many characters of a value. A longer value is cut first.
    MAX_LOOKED_AT = 500
    # A value that is sent is cut to this many characters.
    MAX_VALUE = 200

    INTENT_INPUT = "mindthedragons_intent"
    MODEL_INPUT = "mindthedragons_model"
    LIKE_INPUT = "mindthedragons_like"

    # The start or the end of a word, where a word is made of A-Z, a-z, 0-9 and "_".
    WB = "(?:(?<![A-Za-z0-9_])(?=[A-Za-z0-9_])|(?<=[A-Za-z0-9_])(?![A-Za-z0-9_]))"
    I = Regexp::IGNORECASE

    # How long a text is the way JavaScript counts it, so that limits agree across languages.
    def utf16_length(text)
      text.length + text.each_char.count { |character| character.ord > 0xFFFF }
    end

    JS_SPACE = "\t\n\v\f\r \u00a0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000\ufeff"
    JS_SPACE_ENDS = /\A[#{JS_SPACE}]+|[#{JS_SPACE}]+\z/.freeze

    # Takes spaces off both ends, the same spaces in every language.
    def trim(text)
      text.gsub(JS_SPACE_ENDS, "")
    end

    def strip_spaces(text)
      text.gsub(/\A +| +\z/, "")
    end

    # Writes a number or a yes/no the way JavaScript does: 1.0 is "1", true is "true".
    def number_text(value)
      return "true" if value == true
      return "false" if value == false
      return value.to_s unless value.is_a?(Float)
      return "NaN" if value.nan?
      return value.positive? ? "Infinity" : "-Infinity" if value.infinite?
      return value.to_i.to_s if value == value.floor && value.abs < 1e21

      # Ruby writes 1.0e-07 where JavaScript writes 1e-7, and changes to that form at another size.
      sign = value.negative? ? "-" : ""
      shortest = value.abs.to_s
      digits, power =
        if shortest.include?("e")
          front, back = shortest.split("e")
          [front.delete("."), back.to_i]
        else
          whole, part = shortest.split(".")
          if whole == "0"
            zeros = part[/\A0*/].length
            [part[zeros..], -zeros - 1]
          else
            [whole + part, whole.length - 1]
          end
        end
      digits = digits.sub(/0+\z/, "")
      digits = "0" if digits.empty?
      if power >= 21 || power < -6
        sign + digits[0] + (digits.length > 1 ? "." + digits[1..] : "") + "e" + (power.negative? ? "-" : "+") + power.abs.to_s
      elsif power.negative?
        sign + "0." + ("0" * (-power - 1)) + digits
      elsif digits.length > power + 1
        sign + digits[0..power] + "." + digits[(power + 1)..]
      else
        sign + digits + ("0" * (power + 1 - digits.length))
      end
    end

    def first_characters(text)
      text[0, MAX_LOOKED_AT]
    end

    # An input is private when its name contains one of these anywhere ("accessToken", "emailaddress"),
    PRIVATE_PARTS = %w[
      password passwd passphrase passcode pwd pswd secret token apikey credential cookie session
      email phone ssn socialsecurity cvv iban jwt bearer authoriz creditcard cardnumber birth
      mnemonic recovery passport taxid bankaccount accountnumber routingnumber verificationcode
      securitycode authcode accesscode backupcode resetcode username signature nonce certificate
      connectionstring databaseurl webhook
    ].freeze
    # or when one of its words is one of these ("api_key", "auth"), or when it ends in "key".
    PRIVATE_WORDS = %w[pass pw key keys auth mail card pin otp dob seed login sid sig cc pan cert pem dsn].freeze

    # Capitals to small letters, for the plain letters only, as the patterns here see them.
    def lower(text)
      text.downcase
    end

    # Whether an input's name says that it holds something private. The value of such an input is never sent.
    def private_name?(name)
      flat = lower(name).gsub(/[^a-z0-9]/, "")
      return true if flat.end_with?("key") || PRIVATE_PARTS.any? { |part| flat.include?(part) }

      words = lower(name.gsub(/([a-z0-9])([A-Z])/, '\1 \2')).split(/[^a-z0-9]+/)
      words.any? { |word| PRIVATE_WORDS.include?(word) }
    end

    # Control characters and every kind of space become one plain space, so the patterns below only ever meet " ".
    SPACE_LIKE = /[\u0000-\u0020\u007f-\u00a0\u1680\u2000-\u200b\u2028\u2029\u202f\u205f\u3000\ufeff]+/.freeze
    FULL_WIDTH = /[\uff01-\uff5e]/.freeze
    # Characters nobody sees, Arabic digits, and every kind of hyphen and dash.
    UNSEEN = /[\u00ad\u200b\u2060\ufeff]/.freeze
    ARABIC_DIGIT = /[\u0660-\u0669\u06f0-\u06f9]/.freeze
    HYPHEN_LIKE = /[\u2010-\u2015\u2212]/.freeze

    # A name and password inside an address: "postgres://admin:hunter2@db".
    ADDRESS_WITH_PASSWORD = %r{[a-z][a-z0-9+.-]*://[^ /@:]+:[^ /@]+@}i.freeze
    # "Basic ..." or "Bearer ...", as sent in a sign-in header. The word after it decides.
    SIGN_IN_HEADER = Regexp.new(WB + "(basic|bearer) +([^ ]+)", I).freeze
    # A text that says what a secret is: "password for admin is hunter2", "client_secret: abc123", "api_key=abc123".
    SAYS_SECRET = Regexp.new(
      "(?:password|passwd|passphrase|passcode|pwd|secret|token|apikey|session[_ -]?id|sessid|(?:\\A|[^A-Za-z0-9])(?:pw|pass|key|sid))" \
      "(?:[^A-Za-z0-9.!?][^.!?]{0,39}?)??(?:" + WB + "is" + WB + "|=|:) *([^ ]+)",
      I
    ).freeze
    # The same without "is": "my password hunter2".
    SECRET_THEN_WORD = /(password|passwd|passphrase|passcode|pwd) +([^ ]+)/i.freeze
    # A one-time code: "otp 483920".
    ONE_TIME_CODE = Regexp.new(WB + "(otp|pin) *[:=]? *[0-9]{4,8}" + WB, I).freeze
    # Well-known beginnings of keys.
    KNOWN_KEY = Regexp.new(
      WB + "(sk|pk|rk)[-_][A-Za-z0-9_-]{16,}|" + WB + "(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}|" + WB + "github_pat_[A-Za-z0-9_]{20,}|" +
      WB + "npm_[A-Za-z0-9]{20,}|" + WB + "whsec_[A-Za-z0-9+/=_-]{16,}|" + WB + "SG\\.[A-Za-z0-9_-]{16,}\\.[A-Za-z0-9_-]{16,}|" +
      WB + "xox[abprs]-[A-Za-z0-9-]{10,}|" + WB + "(AKIA|ASIA)[A-Z0-9]{16}" + WB + "|" + WB + "AIza[0-9A-Za-z_-]{20,}|" + WB + "mtd_[A-Za-z0-9_-]{16,}"
    ).freeze
    # A signed token, or any key made of three long parts joined by dots.
    THREE_PARTS = /[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}/.freeze
    # A code in groups of four to six capitals and digits joined by dashes, as recovery codes and licence keys are written.
    GROUPED_CODE = /\A[A-Z0-9]{4,6}(-[A-Z0-9]{4,6}){2,}\z/.freeze
    EMAIL = /[^ @<>"'(),;:]+(@|%40)[^ @<>"'(),;:]+/i.freeze
    SOCIAL_SECURITY_NUMBER = Regexp.new(WB + "[0-9]{3}[- ][0-9]{2}[- ][0-9]{4}" + WB).freeze
    # A phone number or a card number: ten or more digits, with or without separators.
    LONG_NUMBER = %r{\+?[0-9][0-9 ()._/-]{8,}[0-9]}.freeze
    DATE = /[0-9]{4}-[0-9]{2}-[0-9]{2}/.freeze
    NET_ADDRESS = /\A[0-9]{1,3}(\.[0-9]{1,3}){3}\z/.freeze
    # What is written in the place of a secret that was taken out of a text.
    LEFT_OUT = "…"
    # A link: its beginning ("https://", or "www." when it has none), then everything up to the next space.
    LINK = %r{([a-z][a-z0-9+.-]{0,31}://|www\.)([^ ]*)}i.freeze
    # One unbroken piece of letters and digits this long, in the path of a link, is taken for a key.
    LONG_PATH_PIECE = /[A-Za-z0-9]{20,}/.freeze
    # A word given with "=" to a name that says it is secret: "password=hunter", "api_key=abc", "sid=abc".
    GIVEN_SECRET = /(password|passwd|passphrase|passcode|pwd|secret|token|apikey|session[_-]?id|sessid|(?:\A|[^A-Za-z0-9])(?:pw|pass|key|sid|auth|sig|signature|cookie))=[^ ]+/i.freeze
    # An ordinary word: small letters, with or without one capital in front, or capitals only.
    ORDINARY_WORD = /\A(?:[A-Z]?[a-z\u{80}-\u{10FFFF}]+|[A-Z]+)\z/.freeze
    # The signs that can stand around a word.
    AROUND_SIGNS = /\A["'(\[{<]+|["')\]}>.,;:!?]+\z/.freeze
    SIGNS_AFTER = /[.,;!?"')\]]+\z/.freeze
    NOT_LETTER = /[^A-Za-z]/.freeze
    DIGIT = /[0-9]/.freeze
    NOT_DIGIT = /[^0-9]/.freeze
    KEY_MADE_OF = %r{\A[A-Za-z0-9+/=_-]+\z}.freeze
    CAPITAL = /[A-Z]/.freeze
    SMALL = /[a-z]/.freeze
    NOT_PLAIN = /[^A-Za-z0-9]+/.freeze
    WORD_PART = /[A-Za-z0-9_]/.freeze
    BASIC = /\Abasic\z/i.freeze
    TOKEN_WORD = /\Atokens?\z/i.freeze

    # Whether a word looks like a password or a key: five characters or more, with a digit or a sign in it.
    def looks_secret?(word)
      bare = word.sub(SIGNS_AFTER, "")
      bare.length >= 5 && bare.match?(NOT_LETTER)
    end

    # Every match of a pattern in a text, one after the other.
    def matches(text, pattern)
      out = []
      at = 0
      while at <= text.length && (found = pattern.match(text, at))
        out << found
        at = found.end(0) > found.begin(0) ? found.end(0) : found.end(0) + 1
      end
      out
    end

    # Whether any match of a pattern ends in a word that looks like a password or a key.
    def ends_in_secret?(text, pattern)
      matches(text, pattern).any? { |found| looks_secret?(found[found.size - 1] || "") }
    end

    # Whether a word, with the signs around it taken off, is shaped like a key.
    def key_shaped?(bare)
      return true if bare.match?(GROUPED_CODE) && bare.match?(DIGIT)
      # The whole word: long, made only of what keys are made of, with capitals, small letters and digits.
      return true if utf16_length(bare) >= 20 && bare.match?(KEY_MADE_OF) && bare.match?(CAPITAL) && bare.match?(SMALL) && bare.match?(DIGIT)

      # Its unbroken parts: a long part that mixes letters and digits, or capitals and small letters
      # with no pattern to them, or that is very long.
      bare.split(NOT_PLAIN).each do |part|
        next if part.length < 16

        capitals = part.scan(CAPITAL).length
        small = part.scan(SMALL).length
        digits = part.scan(DIGIT).length
        return true if digits.positive? && (capitals + small).positive?
        return true if capitals >= 3 && small >= 3
        return true if part.length >= 32
      end
      false
    end

    # Whether one word of the text, with no spaces in it, looks like a key.
    def looks_like_key?(word)
      bare = word.gsub(AROUND_SIGNS, "")
      # A link is not a key. What could hold a key was taken out of it before.
      return false if bare.include?("://") || bare.start_with?("www.")

      key_shaped?(bare)
    end

    # What is kept of a link: its beginning, the name of its site and the plain parts of its path.
    def clean_link(beginning, rest)
      parts = (rest.split(/[?#]/, -1)[0] || "").split("/", -1)
      parts = [""] if parts.empty?
      site = parts[0]
      path = parts[1..]
      beginning + site[((site.rindex("@") || -1) + 1)..] + path.map { |part| "/" + (key_shaped?(part) || part.match?(LONG_PATH_PIECE) ? LEFT_OUT : part) }.join
    end

    # Whether the word after "Basic" or "Bearer" is an ordinary word and not a sign-in.
    def ordinary_after?(scheme, word)
      bare = word.gsub(AROUND_SIGNS, "")
      scheme.match?(BASIC) ? bare.match?(ORDINARY_WORD) : bare.match?(TOKEN_WORD)
    end

    def narrow(text)
      text.gsub(FULL_WIDTH) { |sign| (sign.ord - 0xFEE0).chr(Encoding::UTF_8) }
    end

    # Writes a text the way the patterns expect it, so that a number or an address cannot pass
    # because of the characters it is written with: full-width letters, signs and digits and Arabic
    # digits become the ordinary ones, every hyphen and dash becomes "-", and characters that nobody
    # sees are left out.
    def plain_signs(text)
      narrow(text.gsub(UNSEEN, "")).gsub(ARABIC_DIGIT) { |sign| (sign.ord & 0xF).to_s }.gsub(HYPHEN_LIKE, "-")
    end

    # Replaces every match of a pattern with what the block gives for it.
    def replace(text, pattern)
      out = +""
      at = 0
      matches(text, pattern).each do |found|
        out << text[at...found.begin(0)] << yield(found)
        at = found.end(0)
      end
      out << text[at..]
    end

    def replace_long_number(whole, found)
      text = found[0]
      before = found.begin(0).positive? ? whole[found.begin(0) - 1] : ""
      after = found.end(0) < whole.length ? whole[found.end(0)] : ""
      # Part of a longer word, such as an id: leave it. A date or a network address: leave it.
      return text if (!before.empty? && before.match?(WORD_PART)) || (!after.empty? && after.match?(WORD_PART))
      return text if text.match?(DATE) || text.match?(NET_ADDRESS)

      text.gsub(NOT_DIGIT, "").length >= 10 ? "[number]" : text
    end

    # Text as the patterns can read it: UTF-8, or nothing when it is not valid text.
    def readable(text)
      text = text.encoding == Encoding::UTF_8 ? text : text.encode(Encoding::UTF_8)
      text.valid_encoding? ? text : nil
    rescue StandardError
      nil
    end

    # Makes a value safe to send, or returns nil when it must not be sent.
    #
    # - An input whose name says it is private (password, token, key, email and so on) is never sent.
    # - Only text, numbers and true or false are sent. Lists and objects are not.
    # - A value with a name and a password inside an address is not sent.
    # - A link keeps its beginning, the name of its site and the plain parts of its path.
    # - A value that looks like a key, a token or a sign-in, or that says what a password is, is not sent.
    # - An email address or a long number inside a text is replaced by a marker.
    # - The text is cut to 200 characters.
    #
    # Known limit: it cannot recognise every secret. That is why values are off until the customer
    # turns them on.
    def safe_value(name, value)
      return nil if private_name?(name.to_s)

      written =
        case value
        when String then readable(value)
        when true, false, Integer, Float then number_text(value)
        end
      return nil if written.nil?

      text = first_characters(written)
      text = plain_signs(text)
      text = strip_spaces(text.gsub(SPACE_LIKE, " "))
      return nil if text.empty?
      return nil if text.match?(ADDRESS_WITH_PASSWORD)

      # Every link is cut down to what cannot hold a secret. The rules below see only what is left of it.
      text = replace(text, LINK) do |found|
        found[1].include?("://") ? clean_link(found[1], found[2]) : clean_link("", found[1] + found[2])
      end
      return nil if text.match?(ONE_TIME_CODE) || text.match?(KNOWN_KEY)
      return nil if ends_in_secret?(text, SIGN_IN_HEADER) || ends_in_secret?(text, SAYS_SECRET) || ends_in_secret?(text, SECRET_THEN_WORD)
      return nil if matches(text, THREE_PARTS).any? { |found| found[0].match?(DIGIT) }
      return nil if text.split(/ /, -1).any? { |word| looks_like_key?(word) }

      # What passed the rules above can still be a sign-in made of plain letters.
      text = replace(text, SIGN_IN_HEADER) do |found|
        ordinary_after?(found[1], found[2]) ? found[0] : found[0][0, found[0].length - found[2].length] + LEFT_OUT
      end
      text = replace(text, GIVEN_SECRET) { |found| found[1] + "=" + LEFT_OUT }
      text = text.gsub(BANK_ACCOUNT, "[number]")
      text = text.gsub(EMAIL, "[email]")
      text = text.gsub(SOCIAL_SECURITY_NUMBER, "[number]")
      whole = text
      text = replace(whole, LONG_NUMBER) { |found| replace_long_number(whole, found) }
      text.length > MAX_VALUE ? text[0, MAX_VALUE - 1] + "…" : text
    rescue StandardError
      nil
    end

    # Signs that turn the direction of the text around them. They can make a text read as something else.
    DIRECTION_MARKS = /[\u202a-\u202e\u2066-\u2069]/.freeze
    # A link with something after the name of its site. What comes after can hold a key or a token.
    LINK_WITH_PATH = Regexp.new(WB + "([a-z][a-z0-9+.-]*://[^ /?#]+)[/?#][^ ]*", I).freeze
    # A word that names a secret, followed by a word with a digit in it: "token abcd1234efgh".
    NAMED_SECRET = Regexp.new(
      "(?:(?:\\A|[^A-Za-z0-9])(?:token|secret|key|sid|session[_ -]?id|sessid)|" + WB + "(?:code|pin|otp))(?:[ :=#\"'_-]+|" + WB + ")([^ ]*)",
      I
    ).freeze
    # A text that speaks of signing in: "login failed", "wrong credentials", "authentication", "password".
    SPEAKS_OF_SIGN_IN = /(?:\A|[^A-Za-z])(?:log[ -]?[io]n|sign[ -]?in)|credential|creds|auth|passw|pwd/i.freeze
    # A word made of two parts joined by one ":" or "/", as a name and its password are written: "admin:hunter2".
    NAME_AND_SECRET = %r{\A[^:/]+[:/]([^:/]+)\z}.freeze
    # A bank account number as it is written across borders (IBAN).
    BANK_ACCOUNT = Regexp.new(WB + "[A-Z]{2}[0-9]{2}(?: ?[A-Z0-9]{4}){2,7}(?: ?[A-Z0-9]{1,3})?" + WB).freeze

    def digit_and_length?(word)
      bare = word.sub(SIGNS_AFTER, "")
      bare.length >= 5 && bare.match?(DIGIT)
    end

    # Makes a sentence an agent or a server wrote safe to send, or returns nil when it must not be sent.
    #
    # A sentence gets a few more rules before it goes through safe_value: a link keeps only the
    # name of its site, a sentence that names a secret and then gives a word with a digit in it is
    # not sent, a name and a password written as one word are not sent, and a bank account number is
    # replaced by a marker.
    def safe_reason(reason)
      return nil unless reason.is_a?(String)

      text = readable(reason)
      return nil if text.nil?

      text = first_characters(text)
      text = plain_signs(text)
      text = text.gsub(DIRECTION_MARKS, "")
      text = strip_spaces(text.gsub(SPACE_LIKE, " "))
      return nil if matches(text, NAMED_SECRET).any? { |found| digit_and_length?(found[1] || "") }

      cut = replace(text, LINK_WITH_PATH) { |found| found[1] + "/…" }
      cut = cut.gsub(BANK_ACCOUNT, "[number]")
      if cut.match?(SPEAKS_OF_SIGN_IN)
        cut.split(/ /, -1).each do |word|
          pair = NAME_AND_SECRET.match(word)
          return nil if pair && digit_and_length?(pair[1])
        end
      end
      safe_value(INTENT_INPUT, cut)
    rescue StandardError
      nil
    end

    MAX_MODEL_NAME = 64
    MAX_MODEL_WORDS = 4
    MODEL_NAME = %r{\A[A-Za-z0-9][A-Za-z0-9 ._:/()-]*\z}.freeze
    MODEL_DATE = Regexp.new(WB + "20[0-9]{2}-?(0[1-9]|1[0-2])-?(0[1-9]|[12][0-9]|3[01])" + WB).freeze
    NUMBER_GOES_ON = %r{\A[ ._:/()-]*[0-9]}.freeze
    DIGIT_RUN = %r{[0-9][0-9 ._:/()-]*}.freeze
    SITE_WITH_PATH = %r{[A-Za-z]\.[A-Za-z]{2,}(/|:[0-9])}.freeze
    SECRET_WORD = Regexp.new(WB + "(token|secret|key|passcode|pass|pw|pin|otp)" + WB + "[ :=#]+[^ ]*[0-9]", I).freeze
    LONG_PIECE = /[A-Za-z0-9]{16,}/.freeze
    LETTER = /[A-Za-z]/.freeze
    NOT_A_MODEL = [
      "unknown", "none", "null", "undefined", "n/a", "na", "not sure", "unsure", "ai", "an ai", "assistant", "ai assistant", "an ai assistant",
      "llm", "language model", "large language model", "a large language model"
    ].freeze

    # Reads what an agent wrote as the name of its AI model. Returns the name in small letters, or nil.
    def model_name(given)
      return nil unless given.is_a?(String)

      text = readable(given)
      return nil if text.nil?

      text = first_characters(text)
      text = narrow(text)
      text = text.gsub(HYPHEN_LIKE, "-")
      text = strip_spaces(text.gsub(SPACE_LIKE, " "))
      return nil if text.empty? || text.length > MAX_MODEL_NAME || !text.match?(MODEL_NAME) || !text.match?(LETTER)
      return nil if text.include?("//") || text.include?(":/") || text.split(/ /, -1).length > MAX_MODEL_WORDS
      return nil if text.match?(SITE_WITH_PATH) || text.match?(SECRET_WORD) || NOT_A_MODEL.include?(text.downcase)

      # One date is set aside, unless more digits follow it: then it is part of a longer number.
      rest = text
      date = MODEL_DATE.match(text)
      rest = text[0...date.begin(0)] + "x" + text[date.end(0)..] if date && !text[date.end(0)..].match?(NUMBER_GOES_ON)
      return nil if rest.gsub(NOT_DIGIT, "").length >= 13
      return nil if matches(rest, DIGIT_RUN).any? { |run| run[0].gsub(NOT_DIGIT, "").length >= 9 }
      return nil if matches(rest, LONG_PIECE).any? { |piece| piece[0].match?(DIGIT) && piece[0].match?(LETTER) }
      return nil if safe_value(MODEL_INPUT, rest) != rest

      text.downcase
    rescue StandardError
      nil
    end

    PLAIN_ID = /\A[A-Za-z0-9][A-Za-z0-9_.:|-]{0,127}\z/.freeze
    KEY_IN_ID = /(\A|[^A-Za-z0-9])((sk|pk|rk)[-_][A-Za-z0-9_-]{16,}|glpat-[A-Za-z0-9_-]{16,}|ya29[.][A-Za-z0-9_-]{16,})/.freeze
    SOCIAL_SECURITY_ID = /\A[0-9]{3}-[0-9]{2}-[0-9]{4}\z/.freeze

    # Whether an ID may be sent as it is, once the customer turned real IDs on. Only a plain ID may.
    def plain_id?(value)
      return false unless value.is_a?(String)

      value = readable(value)
      return false if value.nil?
      return false if !value.match?(PLAIN_ID) || value.match?(KNOWN_KEY) || value.match?(KEY_IN_ID) || value.match?(SOCIAL_SECURITY_ID)

      matches(value, THREE_PARTS).none? { |found| found[0].match?(DIGIT) }
    rescue StandardError
      false
    end

    # Reads an agent's answer to the like question. Only a 1 or a 0 counts. What the agent wrote is never sent.
    def like_answer(given)
      answer = given.is_a?(String) && given.length <= 8 ? trim(given) : given
      return "yes" if answer == true || answer == "1" || ((answer.is_a?(Integer) || answer.is_a?(Float)) && answer == 1)
      return "no" if answer == false || answer == "0" || ((answer.is_a?(Integer) || answer.is_a?(Float)) && answer.zero?)

      nil
    rescue StandardError
      nil
    end

    # ---- When a user's account was created ----

    NEW_USER_MS = 24 * 60 * 60 * 1000
    CLOCK_SLACK_MS = 5 * 60 * 1000
    ISO_TIME = /\A([0-9]{4})-([0-9]{2})-([0-9]{2})[Tt ]([0-9]{2}):([0-9]{2})(?::([0-9]{2})(?:\.([0-9]{1,9}))?)? ?([Zz]|[+-][0-9]{2}(?::?[0-9]{2})?)?\z/.freeze
    DATE_ONLY = /\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/.freeze
    HTTP_TIME = /\A[A-Za-z]{3}, ([0-9]{1,2}) ([A-Za-z]{3}) ([0-9]{4}) ([0-9]{2}):([0-9]{2}):([0-9]{2}) (GMT|UTC|[+-][0-9]{4})\z/.freeze
    NUMBER_TIME = /\A[0-9]{9,13}\z/.freeze
    MONTHS = %w[jan feb mar apr may jun jul aug sep oct nov dec].freeze

    # A number as a moment in time. Below the limit it is seconds since 1970. Above, milliseconds.
    def number_time(value)
      value < 100_000_000_000 ? value * 1000.0 : value.to_f
    end

    def time_ms(moment)
      moment.to_r * 1000
    end

    def month_start_ms(year, month)
      time_ms(Time.utc(year, month, 1)).to_f
    end

    # Reads text as a moment in time, in milliseconds since 1970, or NaN. Text with no time zone is read as UTC.
    def text_time(given)
      text = trim(given)
      return number_time(text.to_i) if text.match?(NUMBER_TIME)

      http = HTTP_TIME.match(text)
      if http
        month = MONTHS.index(http[2].downcase)
        return Float::NAN if month.nil?

        zone = http[7]
        offset = %w[GMT UTC].include?(zone) ? 0 : (zone.start_with?("-") ? -1 : 1) * (zone[1, 2].to_i * 60 + zone[3, 2].to_i)
        return month_start_ms(http[3].to_i, month + 1) + ((http[1].to_i - 1) * 86_400 + http[4].to_i * 3600 + http[5].to_i * 60 + http[6].to_i) * 1000 - offset * 60_000
      end
      parts = ISO_TIME.match(text)
      return Float::NAN unless parts

      year, month, day, hour, minute, second = (1..6).map { |at| (parts[at] || "0").to_i }
      return Float::NAN if month < 1 || month > 12 || day < 1 || day > 31 || hour > 23 || minute > 59 || second > 60

      milliseconds = ((parts[7] || "") + "000")[0, 3].to_i
      offset_minutes = 0
      zone = parts[8] || "Z"
      unless %w[Z z].include?(zone)
        digits = zone[1..].delete(":")
        offset_minutes = (zone.start_with?("-") ? -1 : 1) * (digits[0, 2].to_i * 60 + (digits[2, 2] || "0").to_i)
      end
      # A day past the end of its month runs on into the next month, as it does in every language.
      month_start_ms(year, month) + ((day - 1) * 86_400 + hour * 3600 + minute * 60 + second) * 1000 + milliseconds - offset_minutes * 60_000
    rescue StandardError
      Float::NAN
    end

    # Whether a text is written as a date, with or without a time of day.
    def looks_like_date?(text)
      trimmed = trim(text)
      utf16_length(trimmed) <= 40 && (trimmed.match?(DATE_ONLY) || trimmed.match?(ISO_TIME) || trimmed.match?(HTTP_TIME))
    end

    # Whether a name says when the user's account was created: "user_created", and the ways it is easily written differently.
    def says_when_created?(name)
      %w[usercreated usercreatedat].include?(name.to_s.delete("_-").downcase)
    end

    # Whether the user of a call is new: their account was created less than a day before the call.
    #
    # It is worked out here, on the customer's server. Only the yes or no is sent, never the date.
    # nil means it is not known.
    def new_user?(given, call_at_ms)
      return nil unless given.is_a?(Hash)

      name = %w[user_created userCreated].find { |one| given.key?(one) }
      name ||= given.keys.find { |one| one.is_a?(String) && says_when_created?(one) }
      return nil if name.nil?

      raw = given[name]
      created =
        if raw.is_a?(Time)
          time_ms(raw).to_f
        elsif raw == true || raw == false
          return nil
        elsif raw.is_a?(Integer) || raw.is_a?(Float)
          number_time(raw)
        elsif raw.is_a?(String) && utf16_length(raw) <= 40
          text_time(raw)
        elsif !raw.is_a?(String) && raw.respond_to?(:hour) && raw.respond_to?(:to_time)
          # A date with a time of day, as some frameworks hold it.
          time_ms(raw.to_time).to_f
        else
          return nil
        end
      return nil if !created.finite? || created <= 0 || !call_at_ms.to_f.finite?

      age = call_at_ms - created
      return nil if age < -CLOCK_SLACK_MS

      age < NEW_USER_MS
    rescue StandardError
      nil
    end

    # ---- The address a server was reached at ----

    # The ends of names that are kept for private networks, test setups and this computer.
    PRIVATE_ENDINGS = %w[
      .localhost .local .localdomain .internal .intranet .intra .private .priv .lan .home .corp .arpa .svc
      .cluster .default .consul .box .ts.net .onion .dmz .vpc .test .example .invalid
    ].freeze
    LAST_PART = /\A([a-z]{2,24}|xn--[a-z0-9-]{1,59})\z/.freeze
    NAME_PART = /\A[a-z0-9-]{1,24}\z/.freeze
    HTTPS_ADDRESS = %r{\Ahttps://(?:[^/?#@]*@)?([^/?#:@\[\]]+)(?::([0-9]*))?(?:[/?#].*)?\z}im.freeze

    # The address a server was reached at, in the form that may leave this server, or nil.
    #
    # What is left is "https://", the server's public name, a port of its own, and "/". Never a
    # path, a query or a sign-in, never a request that came over plain http, never a number address
    # or a private name, and never a name with a part that could be the ID of one customer.
    def public_address(seen)
      return nil if !seen.is_a?(String) || seen.bytesize > 8000

      seen = readable(seen)
      return nil if seen.nil? || utf16_length(seen) > 2000

      found = HTTPS_ADDRESS.match(trim(seen))
      return nil unless found

      host = found[1].downcase
      return nil if host.length > 253 || PRIVATE_ENDINGS.any? { |ending| host.end_with?(ending) }

      parts = host.split(".", -1)
      return nil if parts.length < 2
      # The last part is a plain ending such as "com", never a number.
      return nil unless parts[-1].match?(LAST_PART)
      return nil unless parts.all? { |part| part.match?(NAME_PART) && part.scan(DIGIT).length <= 2 }

      port = ""
      unless found[2].nil? || found[2].empty?
        return nil if found[2].length > 5

        number = found[2].to_i
        return nil if number < 1 || number > 65_535

        port = ":" + number.to_s unless number == 443
      end
      "https://" + host + port + "/"
    rescue StandardError
      nil
    end

    # Keeps a header value to plain printable characters and 200 characters at most.
    def header_text(value)
      return "" unless value.is_a?(String)

      value.b.gsub(/[^\x20-\x7E]/n, "")[0, 200].force_encoding(Encoding::UTF_8)
    rescue StandardError
      ""
    end
  end
end

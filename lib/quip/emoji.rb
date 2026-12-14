# frozen_string_literal: true

module Quip
  # Common Slack emoji shortcodes for compose typeahead. Custom workspace
  # emoji are merged in on top by Store#load_emoji (via emoji.list).
  # Order here doesn't matter — matches are sorted at query time.
  module Emoji
    REACTIONS = %w[
      +1 -1 100 tada bangbang exclamation question warning no_entry no_entry_sign
      white_check_mark ballot_box_with_check heavy_check_mark x o
    ].freeze

    FACES = %w[
      grinning grin smiley smile sweat_smile relaxed blush innocent
      star_struck partying_face thinking_face pleading_face zany_face
      neutral_face expressionless no_mouth smirk unamused roll_eyes
      grimacing relieved pensive confused worried
      slightly_smiling_face slightly_frowning_face frowning_face
      pouting_face angry sob cry disappointed disappointed_relieved
      scream fearful cold_sweat flushed dizzy_face exploding_head
      raised_eyebrow face_with_hand_over_mouth nerd_face sunglasses
      sleeping yum money_mouth_face hugging_face
      joy laughing wink upside_down_face
      kissing_heart kissing kissing_closed_eyes kissing_smiling_eyes
      stuck_out_tongue stuck_out_tongue_winking_eye stuck_out_tongue_closed_eyes
    ].freeze

    GESTURES = %w[
      ok_hand point_up point_down point_left point_right v crossed_fingers
      open_hands raised_hands clap pray wave muscle handshake eyes
    ].freeze

    HEARTS = %w[
      heart green_heart yellow_heart blue_heart purple_heart black_heart
      broken_heart two_hearts sparkling_heart
    ].freeze

    SYMBOLS = %w[
      sparkles zap boom collision sweat_drops bomb
      speech_balloon thought_balloon recycle trident bell loudspeaker mega
    ].freeze

    NATURE = %w[
      bulb sun_with_face cloud snowflake rainbow star star2 fire
      rose cherry_blossom sunflower cactus mushroom
    ].freeze

    FOOD = %w[
      coffee beer beers wine_glass cocktail tropical_drink champagne
      baby_bottle pizza taco burrito hamburger
      apple banana strawberry watermelon grapes pineapple
      cake birthday cookie chocolate_bar candy lollipop ice_cream
    ].freeze

    ANIMALS = %w[
      dog cat mouse hamster rabbit fox bear penguin
      monkey monkey_face horse unicorn pig chicken bird duck
      bug paw_prints see_no_evil hear_no_evil speak_no_evil ghost poop
    ].freeze

    OBJECTS = %w[
      memo pencil2 paperclip pushpin round_pushpin clipboard
      file_folder open_file_folder calendar package
      lock unlock key computer laptop floppy_disk telephone_receiver phone
      mag mag_right link moneybag dollar credit_card
      chart_with_upwards_trend bar_chart hammer wrench construction
    ].freeze

    COMMON = (REACTIONS + FACES + GESTURES + HEARTS + SYMBOLS + NATURE + FOOD + ANIMALS + OBJECTS).freeze
  end
end
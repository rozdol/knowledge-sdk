# frozen_string_literal: true

require "digest"

module KnowledgeSDK
  class SemanticIndex
    # Fixed local feature maps. Each row is a bilingual semantic axis.
    # No model registry, dynamic imports, model URLs or executable weights.
    class Model
      AXES = %w[
        car:auto:automobile:vehicle:машина:автомобиль:машину:авто
        repair:fix:service:ремонт:починить:ремонтировать
        buy:purchase:купить:покупка:покупать
        rent:lease:аренда:снять:арендовать
        home:house:apartment:flat:дом:квартира:квартиру:жилье
        trip:travel:journey:поездка:путешествие:туризм
        flight:plane:airplane:рейс:полет:самолет
        ticket:tickets:билет:билеты
        dog:puppy:dogs:пес:собака:щенок
        cat:kitten:cats:кот:кошка:котенок
        work:job:employment:работа:вакансия:работу
        interview:hiring:собеседование:интервью:найм
        study:learn:learning:education:учеба:обучение:изучать
        code:coding:software:programming:код:программирование:программа
        bug:error:defect:ошибка:баг:сбой
        backup:backups:резервирование:резервная:бэкап
        restore:recover:recovery:восстановить:восстановление
        meeting:appointment:встреча:встречу:совещание
        tomorrow:завтра
        money:funds:cash:деньги:средства
        salary:pay:wages:зарплата:оклад
        bank:банка:банк
        sport:sports:fitness:тренировка:спорт
        soccer:football:футбол
        food:meal:dinner:еда:ужин
        cook:cooking:recipe:рецепт:готовить
        music:song:музыка:песня
        guitar:гитара:гитаре
        book:books:книга:книги
        sea:ocean:море:океан
        winter:зима:зимой
        summer:лето:летом
      ].freeze
      VERSION = "axes-1".freeze
      NORMALIZATION = "nfc-lower-yo-1".freeze
      attr_reader :dimension, :digest

      def initialize(name, weights)
        @table = nil
        return load_table(weights) if name == "mean-v1"
        raise ArgumentError if weights
        raise ArgumentError, "unknown local model" unless %w[axes-v1 axes-grams-v1].include?(name)

        @grams = name == "axes-grams-v1"
        @dimension = AXES.length + (@grams ? 256 : 0)
        @digest = Digest::SHA256.hexdigest([VERSION, name, *AXES].join("\n"))
        @terms = {}
        AXES.each_with_index { |row, i| row.split(":").each { |term| @terms[term] = i } }
      end

      def encode(text)
        vector = Array.new(dimension, 0.0)
        text.unicode_normalize(:nfc).downcase.tr("ё", "е").scan(/[\p{L}\p{N}]+/u).each do |word|
          if @table
            embedding = @table[word]
            dimension.times { |i| vector[i] += embedding[i] } if embedding
            next
          end
          axis = @terms[word]
          vector[axis] += 1.0 if axis
          next unless @grams

          weight = 0.55 / Math.sqrt(word.length)
          "^#{word}$".scan(/(?=(...))/u).each do |gram|
            bucket, sign = Digest::SHA256.digest(gram.first).unpack("CC")
            vector[AXES.size + bucket] += sign.odd? ? weight : -weight
          end
        end
        vector
      end

      # Cosine is invariant to division by the number of known tokens.
      def cosine(a, b)
        dot = aa = bb = 0.0
        dimension.times do |i|
          dot += a[i] * b[i]
          aa += a[i] * a[i]
          bb += b[i] * b[i]
        end
        return 0.0 if aa.zero? || bb.zero?

        (dot / Math.sqrt(aa * bb)).clamp(-1.0, 1.0)
      end

      private

      def load_table(weights)
        raise ArgumentError unless weights.is_a?(Hash) && !weights.empty?

        @table = {}
        hash = Digest::SHA256.new.update("mean-v1")
        weights.keys.sort.each do |token|
          vector = weights.fetch(token)
          raise ArgumentError unless token.is_a?(String) && token.match?(/\A[\p{L}\p{N}]+\z/u)
          raise ArgumentError unless vector.is_a?(Array) && vector.size.between?(1, 4096)

          @dimension ||= vector.size
          raise ArgumentError unless vector.size == dimension
          values = vector.map { |v| Float(v) }
          raise ArgumentError unless values.all? { |v| v.finite? && v.abs <= 1e20 }

          @table[token] = values.freeze
          hash.update(JSON.generate([token, values]))
        end
        @digest = hash.hexdigest
      end
    end
  end
end
